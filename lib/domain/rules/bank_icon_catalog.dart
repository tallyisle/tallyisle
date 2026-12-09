import 'dart:convert';

import '../model/codes.dart';

/// A single built-in bank icon entry from `assets/icons/banks/catalog.json`.
///
/// The root national-bank set uses `builtin:bank.<code>`
/// (`reviewStatus == 'reviewed'`), while the extended regional/international
/// library uses `builtin:bank-icon.<code>`
/// (`reviewStatus == 'source_label_only'`). Calibrated commercial, policy,
/// city-commercial, rural-commercial, and foreign/HK/Macau/TW banks participate
/// in automatic institution matching; non-bank regulators/associations (`pbc`,
/// `china-cba`, `csrc`) remain manual-pick only.
final class BankIconDescriptor {
  const BankIconDescriptor({
    required this.reference,
    required this.assetPath,
    this.displayName = '',
    this.aliases = const <String>[],
    this.relatedEntityCode,
    this.reviewStatus = 'source_label_only',
    this.defaultColorHex = '#1565C0',
  });

  final String reference;
  final String assetPath;
  final String displayName;
  final List<String> aliases;
  final String? relatedEntityCode;
  final String reviewStatus;
  final String defaultColorHex;

  String get code => BankIconCatalog.codeFor(reference)!;

  bool get isReviewed => reviewStatus == 'reviewed';

  bool matchesSearch(String rawQuery) {
    final q = normalizeInstitutionMatchInput(rawQuery).toLowerCase();
    if (q.isEmpty) return true;
    if (displayName.toLowerCase().contains(q)) return true;
    if (code.toLowerCase().contains(q)) return true;
    if (reference.toLowerCase().contains(q)) return true;
    for (final alias in aliases) {
      if (alias.toLowerCase().contains(q)) return true;
    }
    return false;
  }

  @override
  String toString() => 'BankIconDescriptor($reference -> $assetPath)';

  @override
  bool operator ==(Object other) {
    return other is BankIconDescriptor &&
        other.reference == reference &&
        other.assetPath == assetPath &&
        other.displayName == displayName &&
        _stringListEquals(other.aliases, aliases) &&
        other.relatedEntityCode == relatedEntityCode &&
        other.reviewStatus == reviewStatus;
  }

  @override
  int get hashCode => Object.hash(
    reference,
    assetPath,
    displayName,
    Object.hashAll(aliases),
    relatedEntityCode,
    reviewStatus,
  );
}

bool _stringListEquals(List<String> a, List<String> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Pure-Dart registry resolving `builtin:bank.<code>` and
/// `builtin:bank-icon.<code>` references to bundled SVG assets.
final class BankIconCatalog {
  BankIconCatalog._(Iterable<BankIconDescriptor> descriptors)
    : entries = List<BankIconDescriptor>.unmodifiable(
        descriptors.toList(growable: false),
      ),
      _byReference = <String, BankIconDescriptor>{
        for (final descriptor in descriptors) descriptor.reference: descriptor,
      } {
    if (_byReference.length != entries.length) {
      throw const FormatException('Duplicate built-in bank icon reference');
    }
  }

  /// Builds a catalog from logical asset paths (used by contract tests).
  factory BankIconCatalog.fromAssetPaths(Iterable<String> assetPaths) {
    final descriptors = <BankIconDescriptor>[];
    final seenReferences = <String>{};

    for (final assetPath in assetPaths) {
      final reference = _referenceFromAssetPath(assetPath);
      if (reference == null) continue;
      if (!seenReferences.add(reference)) {
        throw FormatException('Duplicate built-in bank icon: $reference');
      }
      descriptors.add(
        BankIconDescriptor(
          reference: reference,
          assetPath: assetPath,
          displayName: codeFor(reference)!,
        ),
      );
    }

    descriptors.sort((a, b) => a.reference.compareTo(b.reference));
    return BankIconCatalog._(descriptors);
  }

  /// Builds and validates a catalog from `assets/icons/banks/catalog.json`.
  factory BankIconCatalog.fromJson(String source) {
    final decoded = jsonDecode(source);
    if (decoded is! Map) {
      throw const FormatException('Bank icon catalog root must be an object');
    }

    final rawIcons = decoded['icons'];
    if (rawIcons is! List) {
      throw const FormatException(
        'Bank icon catalog must contain an icons list',
      );
    }

    final descriptors = <BankIconDescriptor>[];
    final seenAssetPaths = <String>{};
    for (final rawIcon in rawIcons) {
      if (rawIcon is! Map) {
        throw const FormatException(
          'Bank icon catalog entry must be an object',
        );
      }
      final item = Map<String, Object?>.from(rawIcon);
      final reference = item['ref'];
      final assetPath = item['assetPath'];
      final displayName = item['displayName'];
      final reviewStatus = item['reviewStatus'];
      final rawAliases = item['aliases'];
      final relatedEntityCode = item['relatedEntityCode'];

      if (reference is! String ||
          assetPath is! String ||
          displayName is! String ||
          reviewStatus is! String ||
          rawAliases is! List ||
          (relatedEntityCode != null && relatedEntityCode is! String)) {
        throw FormatException('Invalid bank icon catalog entry: $item');
      }
      if (rawAliases.any((alias) => alias is! String)) {
        throw FormatException('Bank icon aliases must be strings: $reference');
      }
      if (!isReference(reference)) {
        throw FormatException('Invalid bank icon reference: $reference');
      }
      final code = codeFor(reference)!;
      if (assetPathFor(reference) != assetPath) {
        throw FormatException(
          'Bank icon path does not match reference: $reference -> $assetPath',
        );
      }
      if (!seenAssetPaths.add(assetPath)) {
        throw FormatException('Duplicate bank icon assetPath: $assetPath');
      }
      if (displayName.trim().isEmpty) {
        throw FormatException('Bank icon displayName is empty: $reference');
      }
      if (reviewStatus != 'reviewed' && reviewStatus != 'source_label_only') {
        throw FormatException('Invalid bank icon reviewStatus: $reviewStatus');
      }
      if (reviewStatus == 'reviewed') {
        if (!reference.startsWith(reviewedReferencePrefix) ||
            relatedEntityCode != 'bank.$code') {
          throw FormatException(
            'Reviewed bank icon must use builtin:bank.<code> and '
            'relatedEntityCode=bank.<code>: $reference',
          );
        }
      } else if (!reference.startsWith(libraryReferencePrefix) ||
          relatedEntityCode != null) {
        throw FormatException(
          'Source-label-only bank icon must use builtin:bank-icon.<code> '
          'without relatedEntityCode: $reference',
        );
      }

      final defaultColor =
          bundled._byReference[reference]?.defaultColorHex ?? '#1565C0';
      descriptors.add(
        BankIconDescriptor(
          reference: reference,
          assetPath: assetPath,
          displayName: displayName,
          aliases: List<String>.unmodifiable(rawAliases.cast<String>()),
          relatedEntityCode: relatedEntityCode as String?,
          reviewStatus: reviewStatus,
          defaultColorHex: defaultColor,
        ),
      );
    }

    return BankIconCatalog._(descriptors);
  }

  static const String assetDirectory = 'assets/icons/banks';
  static const String libraryAssetDirectory = '$assetDirectory/library';
  static const String catalogAssetPath = '$assetDirectory/catalog.json';
  static const String licenseAssetPath =
      '$assetDirectory/LICENSE.icongo-bank-logos.txt';
  static const String reviewedReferencePrefix = 'builtin:bank.';
  static const String libraryReferencePrefix = 'builtin:bank-icon.';
  static const String _assetExtension = '.svg';

  static final RegExp _codePattern = RegExp(r'^[a-z0-9]+(?:[_-][a-z0-9]+)*$');

  final List<BankIconDescriptor> entries;
  final Map<String, BankIconDescriptor> _byReference;

  late final List<BankIconDescriptor> reviewedEntries =
      List<BankIconDescriptor>.unmodifiable(
        entries.where((e) => e.isReviewed).toList(growable: false),
      );

  late final List<BankIconDescriptor> libraryEntries =
      List<BankIconDescriptor>.unmodifiable(
        entries.where((e) => !e.isReviewed).toList(growable: false),
      );

  /// Verifies 1-to-1 parity between [catalog] and [bundledAssetPaths] from
  /// Flutter's `AssetManifest`.
  static void verifyManifestAssets({
    required BankIconCatalog catalog,
    required Iterable<String> bundledAssetPaths,
  }) {
    final bundledSet = bundledAssetPaths.toSet();
    final missing = catalog.entries
        .where((entry) => !bundledSet.contains(entry.assetPath))
        .map((entry) => entry.assetPath)
        .toList();
    if (missing.isNotEmpty) {
      throw FormatException(
        'Bank icon catalog references assets missing from AssetManifest: $missing',
      );
    }

    final catalogPaths = catalog.entries
        .map((entry) => entry.assetPath)
        .toSet();
    final unregistered = bundledSet
        .where(_isBankSvgAssetPath)
        .where((assetPath) => !catalogPaths.contains(assetPath))
        .toList();
    if (unregistered.isNotEmpty) {
      throw FormatException(
        'Bundled bank SVGs missing from catalog.json: $unregistered',
      );
    }
  }

  BankIconDescriptor? descriptorFor(String? reference) =>
      reference == null ? null : _byReference[reference.trim()];

  String? pathFor(String? reference) => descriptorFor(reference)?.assetPath;

  static String referenceFor(String code) {
    if (!_isValidCode(code)) {
      throw ArgumentError.value(code, 'code', 'Invalid bank icon code');
    }
    return '$reviewedReferencePrefix$code';
  }

  static String libraryReferenceFor(String code) {
    if (!_isValidCode(code)) {
      throw ArgumentError.value(code, 'code', 'Invalid bank icon code');
    }
    return '$libraryReferencePrefix$code';
  }

  static String assetPathForCode(String code) {
    if (!_isValidCode(code)) {
      throw ArgumentError.value(code, 'code', 'Invalid bank icon code');
    }
    return '$assetDirectory/$code$_assetExtension';
  }

  static String libraryAssetPathForCode(String code) {
    if (!_isValidCode(code)) {
      throw ArgumentError.value(code, 'code', 'Invalid bank icon code');
    }
    return '$libraryAssetDirectory/$code$_assetExtension';
  }

  static String? assetPathFor(String? reference) {
    final code = codeFor(reference);
    if (code == null) return null;
    if (reference!.startsWith(reviewedReferencePrefix)) {
      return assetPathForCode(code);
    }
    return libraryAssetPathForCode(code);
  }

  static String? codeFor(String? reference) {
    if (reference == null) return null;
    String? code;
    if (reference.startsWith(reviewedReferencePrefix)) {
      code = reference.substring(reviewedReferencePrefix.length);
    } else if (reference.startsWith(libraryReferencePrefix)) {
      code = reference.substring(libraryReferencePrefix.length);
    }
    return code != null && _isValidCode(code) ? code : null;
  }

  static bool isReference(String? reference) => codeFor(reference) != null;

  static bool _isValidCode(String code) => _codePattern.hasMatch(code);

  static String? _referenceFromAssetPath(String assetPath) {
    if (assetPath.startsWith('$libraryAssetDirectory/') &&
        assetPath.endsWith(_assetExtension)) {
      final code = assetPath.substring(
        libraryAssetDirectory.length + 1,
        assetPath.length - _assetExtension.length,
      );
      if (_isValidCode(code) && !code.contains('/')) {
        return libraryReferenceFor(code);
      }
      return null;
    }

    if (assetPath.startsWith('$assetDirectory/') &&
        assetPath.endsWith(_assetExtension)) {
      final code = assetPath.substring(
        assetDirectory.length + 1,
        assetPath.length - _assetExtension.length,
      );
      if (_isValidCode(code) && !code.contains('/')) {
        return referenceFor(code);
      }
    }
    return null;
  }

  static bool _isBankSvgAssetPath(String assetPath) =>
      _referenceFromAssetPath(assetPath) != null;

  /// Pre-validated synchronous snapshot of `assets/icons/banks/catalog.json`
  /// (19 reviewed institutions + 194 manual-pick library icons).
  static final BankIconCatalog
  bundled = BankIconCatalog._(const <BankIconDescriptor>[
    BankIconDescriptor(
      reference: 'builtin:bank-icon.pbc',
      assetPath: 'assets/icons/banks/library/pbc.svg',
      displayName: '中国人民银行',
      aliases: const <String>['pbc', '央行', '人民银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50619',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.boc',
      assetPath: 'assets/icons/banks/boc.svg',
      displayName: '中国银行',
      aliases: const <String>['中行', 'BOC', '中银', '中银香港', '香港中银', 'BOCHK'],
      relatedEntityCode: 'bank.boc',
      reviewStatus: 'reviewed',
      defaultColorHex: '#B81C22',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.icbc',
      assetPath: 'assets/icons/banks/icbc.svg',
      displayName: '中国工商银行',
      aliases: const <String>[
        '工商银行',
        '工行',
        'ICBC',
        '工银',
        '工银e生活',
        '宇宙行',
        '牡丹卡',
        '牡丹灵通卡',
      ],
      relatedEntityCode: 'bank.icbc',
      reviewStatus: 'reviewed',
      defaultColorHex: '#CF0106',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.abc',
      assetPath: 'assets/icons/banks/abc.svg',
      displayName: '中国农业银行',
      aliases: const <String>['农业银行', '农行', 'ABC', '农银', '金穗卡'],
      relatedEntityCode: 'bank.abc',
      reviewStatus: 'reviewed',
      defaultColorHex: '#009882',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.ccb',
      assetPath: 'assets/icons/banks/ccb.svg',
      displayName: '中国建设银行',
      aliases: const <String>['建设银行', '建行', 'CCB', '建银', '龙卡', '建行生活', '龙支付'],
      relatedEntityCode: 'bank.ccb',
      reviewStatus: 'reviewed',
      defaultColorHex: '#06569F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.bocom',
      assetPath: 'assets/icons/banks/bocom.svg',
      displayName: '交通银行',
      aliases: const <String>['交行', 'BOCOM', '交银', '买单吧', 'BANKCOMM'],
      relatedEntityCode: 'bank.bocom',
      reviewStatus: 'reviewed',
      defaultColorHex: '#00367A',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bosc',
      assetPath: 'assets/icons/banks/library/bosc.svg',
      displayName: '上海银行',
      aliases: const <String>['bosc', '上银', '上银美好生活'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0F469B',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.cdb',
      assetPath: 'assets/icons/banks/library/cdb.svg',
      displayName: '国家开发银行',
      aliases: const <String>['cdb', '国开行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.citic',
      assetPath: 'assets/icons/banks/citic.svg',
      displayName: '中信银行',
      aliases: const <String>['中信', 'CITIC', '信银', '信银国际', '动卡空间', 'CNCB'],
      relatedEntityCode: 'bank.citic',
      reviewStatus: 'reviewed',
      defaultColorHex: '#D7000F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.cmb',
      assetPath: 'assets/icons/banks/cmb.svg',
      displayName: '招商银行',
      aliases: const <String>['招行', 'CMB', '招银', '招商', '掌上生活'],
      relatedEntityCode: 'bank.cmb',
      reviewStatus: 'reviewed',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jsbchina',
      assetPath: 'assets/icons/banks/library/jsbchina.svg',
      displayName: '江苏银行',
      aliases: const <String>['jsbchina', '苏银'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#005BAC',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.psbc',
      assetPath: 'assets/icons/banks/psbc.svg',
      displayName: '中国邮政储蓄银行',
      aliases: const <String>[
        '邮储银行',
        '邮储',
        'PSBC',
        '邮政储蓄',
        '邮政银行',
        '中邮银行',
        '邮银',
        '中邮储',
      ],
      relatedEntityCode: 'bank.psbc',
      reviewStatus: 'reviewed',
      defaultColorHex: '#118A3F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofbeijing',
      assetPath: 'assets/icons/banks/library/bankofbeijing.svg',
      displayName: '北京银行',
      aliases: const <String>['bankofbeijing', '北银', '掌上京彩', '北京市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50012',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.cgb',
      assetPath: 'assets/icons/banks/cgb.svg',
      displayName: '广发银行',
      aliases: const <String>['广发', 'CGB', '广东发展银行', '发现精彩', 'GDB'],
      relatedEntityCode: 'bank.cgb',
      reviewStatus: 'reviewed',
      defaultColorHex: '#BD0016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.ceb',
      assetPath: 'assets/icons/banks/ceb.svg',
      displayName: '中国光大银行',
      aliases: const <String>['光大银行', '光大', 'CEB', '光银', '阳光惠生活'],
      relatedEntityCode: 'bank.ceb',
      reviewStatus: 'reviewed',
      defaultColorHex: '#6B1785',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.eximbank',
      assetPath: 'assets/icons/banks/library/eximbank.svg',
      displayName: '中国进出口银行',
      aliases: const <String>['eximbank', '进出口银行', '进出口行', '口行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#004098',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.cmbc',
      assetPath: 'assets/icons/banks/cmbc.svg',
      displayName: '中国民生银行',
      aliases: const <String>['民生银行', '民生', 'CMBC', '民银', '全民生活'],
      relatedEntityCode: 'bank.cmbc',
      reviewStatus: 'reviewed',
      defaultColorHex: '#006CA9',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.pingan',
      assetPath: 'assets/icons/banks/pingan.svg',
      displayName: '平安银行',
      aliases: const <String>['平安', 'PAB', '平银', '平安口袋', '深发展', '深圳发展银行'],
      relatedEntityCode: 'bank.pingan',
      reviewStatus: 'reviewed',
      defaultColorHex: '#EC681B',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.hxb',
      assetPath: 'assets/icons/banks/hxb.svg',
      displayName: '华夏银行',
      aliases: const <String>['华夏', 'HXB', '华彩生活'],
      relatedEntityCode: 'bank.hxb',
      reviewStatus: 'reviewed',
      defaultColorHex: '#D80C18',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.spdb',
      assetPath: 'assets/icons/banks/spdb.svg',
      displayName: '上海浦东发展银行',
      aliases: const <String>[
        '浦发银行',
        '浦发',
        'SPDB',
        '浦东发展银行',
        '浦东银行',
        '浦银',
        '浦大喜奔',
      ],
      relatedEntityCode: 'bank.spdb',
      reviewStatus: 'reviewed',
      defaultColorHex: '#012882',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.cib',
      assetPath: 'assets/icons/banks/cib.svg',
      displayName: '兴业银行',
      aliases: const <String>['兴业', 'CIB', '兴银', '兴业生活', '好兴动', '寰宇人生'],
      relatedEntityCode: 'bank.cib',
      reviewStatus: 'reviewed',
      defaultColorHex: '#004785',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.bohai',
      assetPath: 'assets/icons/banks/bohai.svg',
      displayName: '渤海银行',
      aliases: const <String>['渤海', 'CBHB', '渤银'],
      relatedEntityCode: 'bank.bohai',
      reviewStatus: 'reviewed',
      defaultColorHex: '#6FB92C',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.hengfeng',
      assetPath: 'assets/icons/banks/hengfeng.svg',
      displayName: '恒丰银行',
      aliases: const <String>['恒丰', 'HFBANK', 'EGBANK'],
      relatedEntityCode: 'bank.hengfeng',
      reviewStatus: 'reviewed',
      defaultColorHex: '#A88249',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.njcb',
      assetPath: 'assets/icons/banks/library/njcb.svg',
      displayName: '南京银行',
      aliases: const <String>['njcb', '南银', '你好银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#CA1A1D',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.gzcb',
      assetPath: 'assets/icons/banks/library/gzcb.svg',
      displayName: '广州银行',
      aliases: const <String>['gzcb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D82321',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.z-bank',
      assetPath: 'assets/icons/banks/library/z-bank.svg',
      displayName: '武汉众邦银行',
      aliases: const <String>['z-bank', '众邦银行', '众邦'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#2BAEA2',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.czbank',
      assetPath: 'assets/icons/banks/czbank.svg',
      displayName: '浙商银行',
      aliases: const <String>['浙商', 'CZBANK', '浙银'],
      relatedEntityCode: 'bank.czbank',
      reviewStatus: 'reviewed',
      defaultColorHex: '#E60012',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank.zabank',
      assetPath: 'assets/icons/banks/zabank.svg',
      displayName: '众安银行',
      aliases: const <String>['众安', 'ZA Bank', 'ZABank'],
      relatedEntityCode: 'bank.zabank',
      reviewStatus: 'reviewed',
      defaultColorHex: '#00CF9A',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankcz',
      assetPath: 'assets/icons/banks/library/bankcz.svg',
      displayName: '沧州银行',
      aliases: const <String>['bankcz'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.lccb',
      assetPath: 'assets/icons/banks/library/lccb.svg',
      displayName: '廊坊银行',
      aliases: const <String>['lccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#00A0E8',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.chengdebank',
      assetPath: 'assets/icons/banks/library/chengdebank.svg',
      displayName: '承德银行',
      aliases: const <String>['chengdebank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D70110',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.scnhh',
      assetPath: 'assets/icons/banks/library/scnhh.svg',
      displayName: '安徽舒城农村商业银行',
      aliases: const <String>['scnhh', '舒城农商', '舒城农商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D52018',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofas',
      assetPath: 'assets/icons/banks/library/bankofas.svg',
      displayName: '鞍山银行',
      aliases: const <String>['bankofas'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#CC201E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.zgbank',
      assetPath: 'assets/icons/banks/library/zgbank.svg',
      displayName: '自贡银行',
      aliases: const <String>['zgbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#C30E19',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.zhnsb',
      assetPath: 'assets/icons/banks/library/zhnsb.svg',
      displayName: '珠海农商银行',
      aliases: const <String>['zhnsb', '珠海农商', '珠海农村商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#008EBC',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.zybank',
      assetPath: 'assets/icons/banks/library/zybank.svg',
      displayName: '中原银行',
      aliases: const <String>['zybank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#16307F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.zsebank',
      assetPath: 'assets/icons/banks/library/zsebank.svg',
      displayName: '中山农商',
      aliases: const <String>['zsebank', '中山农商银行', '中山农村商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#C00220',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.china-cba',
      assetPath: 'assets/icons/banks/library/china-cba.svg',
      displayName: '中国银行业协会',
      aliases: const <String>['china-cba', '银行业协会'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.norincogroup',
      assetPath: 'assets/icons/banks/library/norincogroup.svg',
      displayName: '兵器财务',
      aliases: const <String>['norincogroup', '兵器工业财务'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#002C6F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.sgb',
      assetPath: 'assets/icons/banks/library/sgb.svg',
      displayName: '中德住房储蓄银行',
      aliases: const <String>['sgb', '中德银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#005BAB',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.zzbank',
      assetPath: 'assets/icons/banks/library/zzbank.svg',
      displayName: '郑州银行',
      aliases: const <String>['zzbank', '郑银'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#ED991F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.cscb',
      assetPath: 'assets/icons/banks/library/cscb.svg',
      displayName: '长沙银行',
      aliases: const <String>['cscb', '快乐e行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D80C18',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.megabank',
      assetPath: 'assets/icons/banks/library/megabank.svg',
      displayName: '兆丰国际商业银行',
      aliases: const <String>['megabank', '兆丰银行', '兆丰商银'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#885A12',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.czcb',
      assetPath: 'assets/icons/banks/library/czcb.svg',
      displayName: '浙江稠州商业银行',
      aliases: const <String>['czcb', '稠州银行', '稠州商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#A72226',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.mintaibank',
      assetPath: 'assets/icons/banks/library/mintaibank.svg',
      displayName: '浙江民泰商行',
      aliases: const <String>['mintaibank', '浙江民泰商业银行', '民泰银行', '民泰商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#ED1C24',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.zj96596',
      assetPath: 'assets/icons/banks/library/zj96596.svg',
      displayName: '浙江农村信用社联合社',
      aliases: const <String>[
        'zj96596',
        '浙江农商联合银行',
        '浙江农村商业联合银行',
        '浙江农信',
        '浙农信',
        '浙农商',
        '丰收互联',
        '丰收卡',
      ],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0A6BAF',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.xmbankonline',
      assetPath: 'assets/icons/banks/library/xmbankonline.svg',
      displayName: '厦门银行',
      aliases: const <String>['xmbankonline', '厦行', '厦银'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#005BAC',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.trcbank',
      assetPath: 'assets/icons/banks/library/trcbank.svg',
      displayName: '天津农商',
      aliases: const <String>['trcbank', '天津农商银行', '天津农村商业银行', '津农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#EA5603',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankoftianjin',
      assetPath: 'assets/icons/banks/library/bankoftianjin.svg',
      displayName: '天津银行',
      aliases: const <String>['bankoftianjin', 'TCCB'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0D579F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.wzcb',
      assetPath: 'assets/icons/banks/library/wzcb.svg',
      displayName: '温州银行',
      aliases: const <String>['wzcb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F9B71F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankwf',
      assetPath: 'assets/icons/banks/library/bankwf.svg',
      displayName: '潍坊银行',
      aliases: const <String>['bankwf'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D70E19',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.wrcb',
      assetPath: 'assets/icons/banks/library/wrcb.svg',
      displayName: '无锡农商',
      aliases: const <String>['wrcb', '无锡农商银行', '无锡农村商业银行', '无锡银行', '锡农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D31219',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jx-bank',
      assetPath: 'assets/icons/banks/library/jx-bank.svg',
      displayName: '江西银行',
      aliases: const <String>['jx-bank', '南昌银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0061AE',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jinzhoubank',
      assetPath: 'assets/icons/banks/library/jinzhoubank.svg',
      displayName: '锦州银行',
      aliases: const <String>['jinzhoubank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.lzbank',
      assetPath: 'assets/icons/banks/library/lzbank.svg',
      displayName: '兰州银行',
      aliases: const <String>['lzbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#00509E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.lzccb',
      assetPath: 'assets/icons/banks/library/lzccb.svg',
      displayName: '泸州银行',
      aliases: const <String>['lzccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#A62626',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.lsbankchina',
      assetPath: 'assets/icons/banks/library/lsbankchina.svg',
      displayName: '莱商银行',
      aliases: const <String>['lsbankchina', '莱芜市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F2931E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.lsccb',
      assetPath: 'assets/icons/banks/library/lsccb.svg',
      displayName: '乐山市商业银行',
      aliases: const <String>['lsccb', '乐山银行', '乐山商行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#DA251C',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.klb',
      assetPath: 'assets/icons/banks/library/klb.svg',
      displayName: '昆仑银行',
      aliases: const <String>['klb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#ED9F2D',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ksrcb',
      assetPath: 'assets/icons/banks/library/ksrcb.svg',
      displayName: '昆山农商',
      aliases: const <String>['ksrcb', '昆山农商银行', '昆山农村商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#A40000',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jjccb',
      assetPath: 'assets/icons/banks/library/jjccb.svg',
      displayName: '九江银行',
      aliases: const <String>['jjccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.nbcb',
      assetPath: 'assets/icons/banks/library/nbcb.svg',
      displayName: '宁波银行',
      aliases: const <String>['nbcb', '宁银', '甬行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F2933B',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofnx',
      assetPath: 'assets/icons/banks/library/bankofnx.svg',
      displayName: '宁夏银行',
      aliases: const <String>['bankofnx'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#EC1D24',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankgy',
      assetPath: 'assets/icons/banks/library/bankgy.svg',
      displayName: '贵阳银行',
      aliases: const <String>['bankgy'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E70012',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bgzchina',
      assetPath: 'assets/icons/banks/library/bgzchina.svg',
      displayName: '贵州银行',
      aliases: const <String>['bgzchina'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#DE0112',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofdl',
      assetPath: 'assets/icons/banks/library/bankofdl.svg',
      displayName: '大连银行',
      aliases: const <String>['bankofdl'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#C7000C',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bjrcb',
      assetPath: 'assets/icons/banks/library/bjrcb.svg',
      displayName: '北京农商银行',
      aliases: const <String>['bjrcb', '北京农商', '北京农商行', '北京农村商业银行', '京农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#C8171E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bd-bank',
      assetPath: 'assets/icons/banks/library/bd-bank.svg',
      displayName: '保定银行',
      aliases: const <String>['bd-bank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#A60D13',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.cqrcb',
      assetPath: 'assets/icons/banks/library/cqrcb.svg',
      displayName: '重庆农商',
      aliases: const <String>['cqrcb', '重庆农商银行', '重庆农村商业银行', '渝农商', '渝农商行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E4181E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.csrcbank',
      assetPath: 'assets/icons/banks/library/csrcbank.svg',
      displayName: '常熟农商',
      aliases: const <String>['csrcbank', '常熟农商银行', '常熟农村商业银行', '常熟银行', '常农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#5A422E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.cycb',
      assetPath: 'assets/icons/banks/library/cycb.svg',
      displayName: '朝阳银行',
      aliases: const <String>['cycb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#025198',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bocd',
      assetPath: 'assets/icons/banks/library/bocd.svg',
      displayName: '成都银行',
      aliases: const <String>['bocd'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F29600',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.cqcbank',
      assetPath: 'assets/icons/banks/library/cqcbank.svg',
      displayName: '重庆银行',
      aliases: const <String>['cqcbank', '重银'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#009F40',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.qdccb',
      assetPath: 'assets/icons/banks/library/qdccb.svg',
      displayName: '青岛银行',
      aliases: const <String>['qdccb', '青银', 'BQD'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D80313',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankqh',
      assetPath: 'assets/icons/banks/library/bankqh.svg',
      displayName: '青海银行',
      aliases: const <String>['bankqh'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#900471',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.uccb',
      assetPath: 'assets/icons/banks/library/uccb.svg',
      displayName: '乌鲁木齐商业银行',
      aliases: const <String>['uccb', '乌鲁木齐银行', '乌鲁木齐市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#005DA9',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankoftieling',
      assetPath: 'assets/icons/banks/library/bankoftieling.svg',
      displayName: '铁岭银行',
      aliases: const <String>['bankoftieling'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D61919',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.whrcbank',
      assetPath: 'assets/icons/banks/library/whrcbank.svg',
      displayName: '武汉农商',
      aliases: const <String>['whrcbank', '武汉农商银行', '武汉农村商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D40019',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.xacbank',
      assetPath: 'assets/icons/banks/library/xacbank.svg',
      displayName: '西安银行',
      aliases: const <String>['xacbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#005DA9',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ncbank',
      assetPath: 'assets/icons/banks/library/ncbank.svg',
      displayName: '宁波通商银行',
      aliases: const <String>['ncbank', '通商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0E70BB',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ncbchina',
      assetPath: 'assets/icons/banks/library/ncbchina.svg',
      displayName: '南洋商业银行',
      aliases: const <String>['ncbchina', '南商银行', '南洋商行', '南商中国'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D60110',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofpj',
      assetPath: 'assets/icons/banks/library/bankofpj.svg',
      displayName: '盘锦银行',
      aliases: const <String>['bankofpj'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E5332B',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.srbank',
      assetPath: 'assets/icons/banks/library/srbank.svg',
      displayName: '上饶银行',
      aliases: const <String>['srbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F8A600',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.sxccb',
      assetPath: 'assets/icons/banks/library/sxccb.svg',
      displayName: '绍兴银行',
      aliases: const <String>['sxccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#1870BB',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.dzccb',
      assetPath: 'assets/icons/banks/library/dzccb.svg',
      displayName: '达州银行',
      aliases: const <String>['dzccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#735222',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.uobchina',
      assetPath: 'assets/icons/banks/library/uobchina.svg',
      displayName: '大华银行',
      aliases: const <String>['uobchina', '大华中国', 'UOB'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.dahsing',
      assetPath: 'assets/icons/banks/library/dahsing.svg',
      displayName: '大新银行',
      aliases: const <String>['dahsing'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#B90A7A',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ordosbank',
      assetPath: 'assets/icons/banks/library/ordosbank.svg',
      displayName: '鄂尔多斯银行',
      aliases: const <String>['ordosbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.gzccb',
      assetPath: 'assets/icons/banks/library/gzccb.svg',
      displayName: '赣州银行',
      aliases: const <String>['gzccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#C7161E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.fuxinbank',
      assetPath: 'assets/icons/banks/library/fuxinbank.svg',
      displayName: '阜新银行',
      aliases: const <String>['fuxinbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#337CC6',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankoffs',
      assetPath: 'assets/icons/banks/library/bankoffs.svg',
      displayName: '抚顺银行',
      aliases: const <String>['bankoffs'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D51719',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hkbea',
      assetPath: 'assets/icons/banks/library/hkbea.svg',
      displayName: '东亚银行',
      aliases: const <String>['hkbea', '东亚', '东亚中国', 'BEA'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#EC1B2E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.dyccb',
      assetPath: 'assets/icons/banks/library/dyccb.svg',
      displayName: '东营银行',
      aliases: const <String>['dyccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#DE0112',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.drcbank',
      assetPath: 'assets/icons/banks/library/drcbank.svg',
      displayName: '东莞农商',
      aliases: const <String>['drcbank', '东莞农商银行', '东莞农村商业银行', '莞农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#9B0F11',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.dongguanbank',
      assetPath: 'assets/icons/banks/library/dongguanbank.svg',
      displayName: '东莞银行',
      aliases: const <String>['dongguanbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#DE0112',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.dzbchina',
      assetPath: 'assets/icons/banks/library/dzbchina.svg',
      displayName: '德州银行',
      aliases: const <String>['dzbchina'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hanabank',
      assetPath: 'assets/icons/banks/library/hanabank.svg',
      displayName: '韩亚银行',
      aliases: const <String>['hanabank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#008375',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hkbchina',
      assetPath: 'assets/icons/banks/library/hkbchina.svg',
      displayName: '汉口银行',
      aliases: const <String>['hkbchina', '武汉市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0086B2',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hebbank',
      assetPath: 'assets/icons/banks/library/hebbank.svg',
      displayName: '河北银行',
      aliases: const <String>['hebbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#154580',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.boy',
      assetPath: 'assets/icons/banks/library/boy.svg',
      displayName: '横滨银行',
      aliases: const <String>['boy'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#00468E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hzbank',
      assetPath: 'assets/icons/banks/library/hzbank.svg',
      displayName: '杭州银行',
      aliases: const <String>['hzbank', '杭银'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0AA1E5',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hzccb',
      assetPath: 'assets/icons/banks/library/hzccb.svg',
      displayName: '湖州银行',
      aliases: const <String>['hzccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#FE0316',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hubeibank',
      assetPath: 'assets/icons/banks/library/hubeibank.svg',
      displayName: '湖北银行',
      aliases: const <String>['hubeibank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#EA1D25',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hangseng',
      assetPath: 'assets/icons/banks/library/hangseng.svg',
      displayName: '恒生银行',
      aliases: const <String>['hangseng', '恒生', '恒生中国'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#FE0009',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hsbc',
      assetPath: 'assets/icons/banks/library/hsbc.svg',
      displayName: '汇丰银行',
      aliases: const <String>['hsbc', '汇丰', '汇丰中国', '香港汇丰'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ocbc',
      assetPath: 'assets/icons/banks/library/ocbc.svg',
      displayName: '华侨银行',
      aliases: const <String>['ocbc', '华侨永亨', '华侨永亨银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jlbank',
      assetPath: 'assets/icons/banks/library/jlbank.svg',
      displayName: '吉林银行',
      aliases: const <String>['jlbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#DC0917',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jn-bank',
      assetPath: 'assets/icons/banks/library/jn-bank.svg',
      displayName: '济宁银行',
      aliases: const <String>['jn-bank', '济宁市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F8A700',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jmrcb',
      assetPath: 'assets/icons/banks/library/jmrcb.svg',
      displayName: '江门农商',
      aliases: const <String>['jmrcb', '江门农商银行', '江门农村商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#04346E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hsbank',
      assetPath: 'assets/icons/banks/library/hsbank.svg',
      displayName: '徽商银行',
      aliases: const <String>['hsbank', '徽行', '徽银'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#C8171E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bohuihe',
      assetPath: 'assets/icons/banks/library/bohuihe.svg',
      displayName: '汇和银行',
      aliases: const <String>['bohuihe', '新疆汇和银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jybank',
      assetPath: 'assets/icons/banks/library/jybank.svg',
      displayName: '江阴农商',
      aliases: const <String>['jybank', '江阴农商银行', '江阴农村商业银行', '江阴银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#00693E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jshbank',
      assetPath: 'assets/icons/banks/library/jshbank.svg',
      displayName: '晋商银行',
      aliases: const <String>['jshbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E74225',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankyellowriver',
      assetPath: 'assets/icons/banks/library/bankyellowriver.svg',
      displayName: '黄河农商',
      aliases: const <String>['bankyellowriver', '黄河农商银行', '宁夏黄河农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D70E25',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.crbank',
      assetPath: 'assets/icons/banks/library/crbank.svg',
      displayName: '华润银行',
      aliases: const <String>['crbank', '珠海华润银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F4A21C',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.citibank',
      assetPath: 'assets/icons/banks/library/citibank.svg',
      displayName: '花旗银行',
      aliases: const <String>['citibank', '花旗', '花旗中国', 'Citi'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#022E72',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.eastwestbank',
      assetPath: 'assets/icons/banks/library/eastwestbank.svg',
      displayName: '华美银行',
      aliases: const <String>['eastwestbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#DC022A',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.grcbank',
      assetPath: 'assets/icons/banks/library/grcbank.svg',
      displayName: '广东农商',
      aliases: const <String>[
        'grcbank',
        '广东农商银行',
        '广州农商',
        '广州农商银行',
        '广州农村商业银行',
      ],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#FFCC00',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.gsbankchina',
      assetPath: 'assets/icons/banks/library/gsbankchina.svg',
      displayName: '甘肃银行',
      aliases: const <String>['gsbankchina'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#CA7038',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.foshanbank',
      assetPath: 'assets/icons/banks/library/foshanbank.svg',
      displayName: '佛山农商',
      aliases: const <String>['foshanbank', '佛山农商银行', '佛山农村商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F07C00',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ccqtgb',
      assetPath: 'assets/icons/banks/library/ccqtgb.svg',
      displayName: '重庆三峡银行',
      aliases: const <String>['ccqtgb', '三峡银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#00639E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.urcb',
      assetPath: 'assets/icons/banks/library/urcb.svg',
      displayName: '杭州联合银行',
      aliases: const <String>['urcb', '杭州联合农村商业银行', '杭联银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0A6BAF',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hznsyh',
      assetPath: 'assets/icons/banks/library/hznsyh.svg',
      displayName: '惠州农商',
      aliases: const <String>['hznsyh', '惠州农商银行', '惠州农村商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#50A01A',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofhld',
      assetPath: 'assets/icons/banks/library/bankofhld.svg',
      displayName: '葫芦岛银行',
      aliases: const <String>['bankofhld'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D70110',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.cmbcn',
      assetPath: 'assets/icons/banks/library/cmbcn.svg',
      displayName: '华商银行',
      aliases: const <String>['cmbcn'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#CF0106',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hrxjbank',
      assetPath: 'assets/icons/banks/library/hrxjbank.svg',
      displayName: '华融湘江银行',
      aliases: const <String>['hrxjbank', '华融湘江', '湘江银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#C00415',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jhccb',
      assetPath: 'assets/icons/banks/library/jhccb.svg',
      displayName: '金华银行',
      aliases: const <String>['jhccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F08300',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.syrcb',
      assetPath: 'assets/icons/banks/library/syrcb.svg',
      displayName: '江苏射阳农商银行',
      aliases: const <String>['syrcb', '射阳农商', '射阳农商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#BC1B25',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.fudian',
      assetPath: 'assets/icons/banks/library/fudian.svg',
      displayName: '富滇银行',
      aliases: const <String>['fudian'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#B41D22',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ghbank',
      assetPath: 'assets/icons/banks/library/ghbank.svg',
      displayName: '广东华兴银行',
      aliases: const <String>['ghbank', '华兴银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#B21E27',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofbbg',
      assetPath: 'assets/icons/banks/library/bankofbbg.svg',
      displayName: '广西北部湾银行',
      aliases: const <String>['bankofbbg', '北部湾银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0068B6',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.gdnybank',
      assetPath: 'assets/icons/banks/library/gdnybank.svg',
      displayName: '广东南粤银行',
      aliases: const <String>['gdnybank', '南粤银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#CE253D',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.fubonchina',
      assetPath: 'assets/icons/banks/library/fubonchina.svg',
      displayName: '富邦华一银行',
      aliases: const <String>['fubonchina', '富邦华一', '富邦银行', 'Fubon'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0095CC',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.societegenerale',
      assetPath: 'assets/icons/banks/library/societegenerale.svg',
      displayName: '法兴银行',
      aliases: const <String>['societegenerale', '法国兴业银行', '法兴'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.firstbank',
      assetPath: 'assets/icons/banks/library/firstbank.svg',
      displayName: '第一银行',
      aliases: const <String>['firstbank', '第一商业银行', '台湾第一银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D5AB48',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.fjhxbank',
      assetPath: 'assets/icons/banks/library/fjhxbank.svg',
      displayName: '福建海峡银行',
      aliases: const <String>['fjhxbank', '海峡银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#047AC6',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.chinadb',
      assetPath: 'assets/icons/banks/library/chinadb.svg',
      displayName: '德意志银行',
      aliases: const <String>['chinadb', 'Deutsche Bank', '德银'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#26298A',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jhrcbank',
      assetPath: 'assets/icons/banks/library/jhrcbank.svg',
      displayName: '建湖农商',
      aliases: const <String>['jhrcbank', '建湖农商银行', '江苏建湖农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#AE935C',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.scotiabank',
      assetPath: 'assets/icons/banks/library/scotiabank.svg',
      displayName: '加拿大丰业银行',
      aliases: const <String>['scotiabank', '丰业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hnnxs',
      assetPath: 'assets/icons/banks/library/hnnxs.svg',
      displayName: '湖南省农村信用社',
      aliases: const <String>[
        'hnnxs',
        '湖南农村商业联合银行',
        '湖南农商联合银行',
        '湖南农信',
        '湘农信',
        '湘农商',
        '湖南农商',
      ],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.tcb-bank',
      assetPath: 'assets/icons/banks/library/tcb-bank.svg',
      displayName: '合作金库银行',
      aliases: const <String>['tcb-bank', '合库银行', '合作金库商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#007A55',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.cathaybk',
      assetPath: 'assets/icons/banks/library/cathaybk.svg',
      displayName: '国泰世华银行',
      aliases: const <String>['cathaybk', '国泰世华'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#058F44',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofamerica',
      assetPath: 'assets/icons/banks/library/bankofamerica.svg',
      displayName: '美国银行',
      aliases: const <String>['bankofamerica', 'Bank of America', '美银', 'BOA'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0060AA',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bmo',
      assetPath: 'assets/icons/banks/library/bmo.svg',
      displayName: '蒙特利尔银行',
      aliases: const <String>['bmo', '满地可银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bangkokbank',
      assetPath: 'assets/icons/banks/library/bangkokbank.svg',
      displayName: '盘谷银行',
      aliases: const <String>['bangkokbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#030098',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.qhdbank',
      assetPath: 'assets/icons/banks/library/qhdbank.svg',
      displayName: '秦皇岛银行',
      aliases: const <String>['qhdbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#015CAA',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.qsbank',
      assetPath: 'assets/icons/banks/library/qsbank.svg',
      displayName: '齐商银行',
      aliases: const <String>['qsbank', '淄博市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.qingbank',
      assetPath: 'assets/icons/banks/library/qingbank.svg',
      displayName: '清远农商',
      aliases: const <String>['qingbank', '清远农商银行', '清远农村商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#A3C400',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.nanhaibank',
      assetPath: 'assets/icons/banks/library/nanhaibank.svg',
      displayName: '南海农商',
      aliases: const <String>['nanhaibank', '南海农商银行', '南海农村商业银行', '佛山南海农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D50030',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jpmorganchina',
      assetPath: 'assets/icons/banks/library/jpmorganchina.svg',
      displayName: '摩根大通银行',
      aliases: const <String>['jpmorganchina', '摩根大通', 'JPMorgan', 'JP Morgan'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#034492',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.lsbchina',
      assetPath: 'assets/icons/banks/library/lsbchina.svg',
      displayName: '临商银行',
      aliases: const <String>['lsbchina', '临沂市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.o-bank',
      assetPath: 'assets/icons/banks/library/o-bank.svg',
      displayName: '王道银行',
      aliases: const <String>['o-bank', '王道商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#EE8215',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.tjbhb',
      assetPath: 'assets/icons/banks/library/tjbhb.svg',
      displayName: '天津滨海农商',
      aliases: const <String>['tjbhb', '天津滨海农商银行', '滨海农商', '滨海农商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#009035',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ts-bank',
      assetPath: 'assets/icons/banks/library/ts-bank.svg',
      displayName: '唐山银行',
      aliases: const <String>['ts-bank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#782A85',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.taccb',
      assetPath: 'assets/icons/banks/library/taccb.svg',
      displayName: '泰安银行',
      aliases: const <String>['taccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.zjtlcb',
      assetPath: 'assets/icons/banks/library/zjtlcb.svg',
      displayName: '泰隆银行',
      aliases: const <String>['zjtlcb', '浙江泰隆商业银行', '泰隆商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F45D3D',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.wuhaicb',
      assetPath: 'assets/icons/banks/library/wuhaicb.svg',
      displayName: '乌海银行',
      aliases: const <String>['wuhaicb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D20819',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.xynsh',
      assetPath: 'assets/icons/banks/library/xynsh.svg',
      displayName: '新沂农商',
      aliases: const <String>['xynsh', '新沂农商银行', '江苏新沂农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D20016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.dbs',
      assetPath: 'assets/icons/banks/library/dbs.svg',
      displayName: '星展银行',
      aliases: const <String>['dbs', '星展', '星展中国'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bcm',
      assetPath: 'assets/icons/banks/library/bcm.svg',
      displayName: '澳门商业银行',
      aliases: const <String>['bcm'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#1D7A74',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.gx966888',
      assetPath: 'assets/icons/banks/library/gx966888.svg',
      displayName: '广西农村信用社',
      aliases: const <String>[
        'gx966888',
        '广西农村商业联合银行',
        '广西农商联合银行',
        '广西农信',
        '桂农信',
        '桂农商',
        '广西农商',
        '桂盛卡',
      ],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#009035',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.guilinbank',
      assetPath: 'assets/icons/banks/library/guilinbank.svg',
      displayName: '桂林银行',
      aliases: const <String>['guilinbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#1984BF',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hrbb',
      assetPath: 'assets/icons/banks/library/hrbb.svg',
      displayName: '哈尔滨银行',
      aliases: const <String>['hrbb', '哈银', '哈行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#EA5C03',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hdcb',
      assetPath: 'assets/icons/banks/library/hdcb.svg',
      displayName: '邯郸银行',
      aliases: const <String>['hdcb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0276C3',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.kbstarchina',
      assetPath: 'assets/icons/banks/library/kbstarchina.svg',
      displayName: '韩国国民银行',
      aliases: const <String>['kbstarchina', 'KB国民银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#FFBF4C',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ibk',
      assetPath: 'assets/icons/banks/library/ibk.svg',
      displayName: '韩国企业银行',
      aliases: const <String>['ibk'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#00A4E2',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.hfrcbc',
      assetPath: 'assets/icons/banks/library/hfrcbc.svg',
      displayName: '合肥科技农商',
      aliases: const <String>['hfrcbc', '合肥科技农商银行', '合肥农商', '合肥农商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jnbank',
      assetPath: 'assets/icons/banks/library/jnbank.svg',
      displayName: '江南农商银行',
      aliases: const <String>[
        'jnbank',
        '江南农商',
        '江南农村商业银行',
        '江苏江南农商',
        '江苏江南农村商业银行',
        '江南银行',
      ],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#9B2021',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jjbank',
      assetPath: 'assets/icons/banks/library/jjbank.svg',
      displayName: '江苏靖江农商',
      aliases: const <String>['jjbank', '靖江农商', '靖江农商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jrnsh',
      assetPath: 'assets/icons/banks/library/jrnsh.svg',
      displayName: '江苏句容农商',
      aliases: const <String>['jrnsh', '句容农商', '句容农商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#AE935C',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jsyxrcb',
      assetPath: 'assets/icons/banks/library/jsyxrcb.svg',
      displayName: '江苏宜兴农商',
      aliases: const <String>['jsyxrcb', '宜兴农商', '宜兴农商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#BA533A',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.cjccb',
      assetPath: 'assets/icons/banks/library/cjccb.svg',
      displayName: '江苏长江商业银行',
      aliases: const <String>['cjccb', '长江商业银行', '长江银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bolz',
      assetPath: 'assets/icons/banks/library/bolz.svg',
      displayName: '柳州银行',
      aliases: const <String>['bolz'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.lj-bank',
      assetPath: 'assets/icons/banks/library/lj-bank.svg',
      displayName: '龙江银行',
      aliases: const <String>['lj-bank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#FBBE02',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.lqrcb',
      assetPath: 'assets/icons/banks/library/lqrcb.svg',
      displayName: '路桥农村合作银行',
      aliases: const <String>['lqrcb', '路桥农商', '路桥农商银行', '台州路桥农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0A6BAF',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.qlbchina',
      assetPath: 'assets/icons/banks/library/qlbchina.svg',
      displayName: '齐鲁银行',
      aliases: const <String>['qlbchina', '济南市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0B5AA4',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.qjccb',
      assetPath: 'assets/icons/banks/library/qjccb.svg',
      displayName: '曲靖市商业银行',
      aliases: const <String>['qjccb', '曲靖银行', '曲靖商行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E30016',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.qzccbank',
      assetPath: 'assets/icons/banks/library/qzccbank.svg',
      displayName: '泉州银行',
      aliases: const <String>['qzccbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#004D99',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofrizhao',
      assetPath: 'assets/icons/banks/library/bankofrizhao.svg',
      displayName: '日照银行',
      aliases: const <String>['bankofrizhao'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F4632F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ubs',
      assetPath: 'assets/icons/banks/library/ubs.svg',
      displayName: '瑞士银行',
      aliases: const <String>['ubs', '瑞银', '瑞士联合银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E60000',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.tf',
      assetPath: 'assets/icons/banks/library/tf.svg',
      displayName: '四川天府银行',
      aliases: const <String>['tf', '天府银行', '南充市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#37474F',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.srcb',
      assetPath: 'assets/icons/banks/library/srcb.svg',
      displayName: '上海农商',
      aliases: const <String>['srcb', '上海农商银行', '上海农村商业银行', '沪农商', '沪农商行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#00469B',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.csxbank',
      assetPath: 'assets/icons/banks/library/csxbank.svg',
      displayName: '三湘银行',
      aliases: const <String>['csxbank', '湖南三湘银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.xib',
      assetPath: 'assets/icons/banks/library/xib.svg',
      displayName: '厦门国际银行',
      aliases: const <String>['xib', '厦国银'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0062AB',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.sdnxs',
      assetPath: 'assets/icons/banks/library/sdnxs.svg',
      displayName: '山东省农村信用社',
      aliases: const <String>[
        'sdnxs',
        '山东农村商业联合银行',
        '山东农商联合银行',
        '山东农信',
        '鲁农信',
        '鲁农商',
        '山东农商',
      ],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50113',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.yamaguchibank',
      assetPath: 'assets/icons/banks/library/yamaguchibank.svg',
      displayName: '山口银行',
      aliases: const <String>['yamaguchibank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#EE161E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.szsccb',
      assetPath: 'assets/icons/banks/library/szsccb.svg',
      displayName: '石嘴山银行',
      aliases: const <String>['szsccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#D2A230',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.sdebank',
      assetPath: 'assets/icons/banks/library/sdebank.svg',
      displayName: '顺德农商',
      aliases: const <String>['sdebank', '顺德农商银行', '顺德农村商业银行', '佛山顺德农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#1A2E92',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.snccb',
      assetPath: 'assets/icons/banks/library/snccb.svg',
      displayName: '遂宁银行',
      aliases: const <String>['snccb'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#438BA7',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.shengjingbank',
      assetPath: 'assets/icons/banks/library/shengjingbank.svg',
      displayName: '盛京银行',
      aliases: const <String>['shengjingbank', '沈阳市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E60019',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.suzhoubank',
      assetPath: 'assets/icons/banks/library/suzhoubank.svg',
      displayName: '苏州银行',
      aliases: const <String>['suzhoubank', '东吴农商', '东吴农村商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#648F34',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.yantaibank',
      assetPath: 'assets/icons/banks/library/yantaibank.svg',
      displayName: '烟台银行',
      aliases: const <String>['yantaibank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#6BB42B',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.bankofyk',
      assetPath: 'assets/icons/banks/library/bankofyk.svg',
      displayName: '营口银行',
      aliases: const <String>['bankofyk'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#004898',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.sinopac',
      assetPath: 'assets/icons/banks/library/sinopac.svg',
      displayName: '永丰银行',
      aliases: const <String>['sinopac'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E62511',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.csrc',
      assetPath: 'assets/icons/banks/library/csrc.svg',
      displayName: '证监会',
      aliases: const <String>['csrc', '中国证监会'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#AD2024',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.zaozhuangbank',
      assetPath: 'assets/icons/banks/library/zaozhuangbank.svg',
      displayName: '枣庄银行',
      aliases: const <String>['zaozhuangbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0088C2',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.sc',
      assetPath: 'assets/icons/banks/library/sc.svg',
      displayName: '渣打银行',
      aliases: const <String>['sc', '渣打', 'Standard Chartered', '渣打中国'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0070AF',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.zxbk',
      assetPath: 'assets/icons/banks/library/zxbk.svg',
      displayName: '正信银行',
      aliases: const <String>['zxbk'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#A11017',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.ccabchina',
      assetPath: 'assets/icons/banks/library/ccabchina.svg',
      displayName: '长安银行',
      aliases: const <String>['ccabchina'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#DE0516',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.lygdfrcb',
      assetPath: 'assets/icons/banks/library/lygdfrcb.svg',
      displayName: '连云港东方农商',
      aliases: const <String>['lygdfrcb', '连云港东方农商银行', '东方农商', '东方农商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#AE935C',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.maybank',
      assetPath: 'assets/icons/banks/library/maybank.svg',
      displayName: '马来亚银行',
      aliases: const <String>['maybank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#F8C213',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.meigin',
      assetPath: 'assets/icons/banks/library/meigin.svg',
      displayName: '名古屋银行',
      aliases: const <String>['meigin'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#009B63',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.rbcroyalbank',
      assetPath: 'assets/icons/banks/library/rbcroyalbank.svg',
      displayName: '加拿大皇家银行',
      aliases: const <String>['rbcroyalbank', 'RBC'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#144B8E',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.abnamro',
      assetPath: 'assets/icons/banks/library/abnamro.svg',
      displayName: '荷兰银行',
      aliases: const <String>['abnamro', 'ABN AMRO'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#029286',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.barclays',
      assetPath: 'assets/icons/banks/library/barclays.svg',
      displayName: '巴克莱银行',
      aliases: const <String>['barclays', '巴克莱'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#009DDF',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.anz',
      assetPath: 'assets/icons/banks/library/anz.svg',
      displayName: '澳新银行',
      aliases: const <String>['anz'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0096D6',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.dandongbank',
      assetPath: 'assets/icons/banks/library/dandongbank.svg',
      displayName: '丹东银行',
      aliases: const <String>['dandongbank'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#B91B24',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.xjkccb',
      assetPath: 'assets/icons/banks/library/xjkccb.svg',
      displayName: '库尔勒市商业银行',
      aliases: const <String>['xjkccb', '库尔勒银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#BE3338',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.jtnsh',
      assetPath: 'assets/icons/banks/library/jtnsh.svg',
      displayName: '九台农商',
      aliases: const <String>['jtnsh', '九台农商银行', '吉林九台农商'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#007733',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.luoyang-szgold',
      assetPath: 'assets/icons/banks/library/luoyang-szgold.svg',
      displayName: '洛阳银行',
      aliases: const <String>['luoyang-szgold'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#003A81',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.mycc',
      assetPath: 'assets/icons/banks/library/mycc.svg',
      displayName: '绵阳商业银行',
      aliases: const <String>['mycc', '绵阳银行', '绵阳市商业银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E60012',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.masrcb',
      assetPath: 'assets/icons/banks/library/masrcb.svg',
      displayName: '马鞍山农商',
      aliases: const <String>['masrcb', '马鞍山农商银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#0086CC',
    ),
    BankIconDescriptor(
      reference: 'builtin:bank-icon.mufg',
      assetPath: 'assets/icons/banks/library/mufg.svg',
      displayName: '东京三菱银行',
      aliases: const <String>['mufg', '三菱日联银行', '三菱东京日联银行', '三菱银行'],
      relatedEntityCode: null,
      reviewStatus: 'source_label_only',
      defaultColorHex: '#E50B1A',
    ),
  ]);
}

/// Metadata for bundled non-bank vector SVGs imported from `qizhang`
/// (payment platforms, social wallets, and colorful account-type badges).
final class ExtraVectorIconSpec {
  const ExtraVectorIconSpec({
    required this.reference,
    required this.canonicalKey,
    required this.assetPath,
    required this.displayName,
    required this.defaultColorHex,
    required this.insetFraction,
    required this.category,
    this.aliases = const <String>[],
  });

  /// Stable `builtin:*` reference (e.g. `'builtin:pay.wechat'`, `'builtin:social.douyin'`).
  final String reference;

  /// Key persisted when picked in TallyIsle (`'wechat_pay'` / `'alipay'` for
  /// backward compatibility, or [reference] for newly added `builtin:*` entries).
  final String canonicalKey;
  final String assetPath;
  final String displayName;
  final String defaultColorHex;
  final double insetFraction;

  /// `'payment'`, `'social'`, or `'type'`.
  final String category;
  final List<String> aliases;

  bool matchesSearch(String rawQuery) {
    final q = normalizeInstitutionMatchInput(rawQuery).toLowerCase();
    if (q.isEmpty) return true;
    if (displayName.toLowerCase().contains(q)) return true;
    if (canonicalKey.toLowerCase().contains(q)) return true;
    if (reference.toLowerCase().contains(q)) return true;
    for (final alias in aliases) {
      if (alias.toLowerCase().contains(q)) return true;
    }
    return false;
  }
}

const List<ExtraVectorIconSpec> extraVectorIconCatalog = <ExtraVectorIconSpec>[
  ExtraVectorIconSpec(
    reference: 'builtin:pay.wechat',
    canonicalKey: 'wechat_pay',
    assetPath: 'assets/icons/wechat.svg',
    displayName: '微信钱包',
    defaultColorHex: '#07C160',
    insetFraction: 0.18,
    category: 'payment',
    aliases: <String>['微信', '微信支付', '微信零钱', '零钱通', '财付通', 'WeChat'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.alipay',
    canonicalKey: 'alipay',
    assetPath: 'assets/icons/alipay.svg',
    displayName: '支付宝',
    defaultColorHex: '#1677FF',
    insetFraction: 0.14,
    category: 'payment',
    aliases: <String>['Alipay', '支付宝钱包', '小荷包'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.huabei',
    canonicalKey: 'huabei',
    assetPath: 'assets/icons/huabei.svg',
    displayName: '花呗',
    defaultColorHex: '#30B4FF',
    insetFraction: 0.16,
    category: 'payment',
    aliases: <String>['蚂蚁花呗', 'Huabei', '信用付'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.baitiao',
    canonicalKey: 'baitiao',
    assetPath: 'assets/icons/baitiao.svg',
    displayName: '京东白条',
    defaultColorHex: '#D12C28',
    insetFraction: 0.16,
    category: 'payment',
    aliases: <String>['白条', 'Baitiao', '分期付'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.yuebao',
    canonicalKey: 'builtin:pay.yuebao',
    assetPath: 'assets/icons/yuebao.svg',
    displayName: '余额宝',
    defaultColorHex: '#F15A4A',
    insetFraction: 0.16,
    category: 'payment',
    aliases: <String>['支付宝余额宝', 'Yuebao', '天弘余额宝'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.ecny',
    canonicalKey: 'builtin:pay.ecny',
    assetPath: 'assets/icons/ecny.svg',
    displayName: '数字人民币',
    defaultColorHex: '#275FF5',
    insetFraction: 0.14,
    category: 'payment',
    aliases: <String>['e-CNY', 'ECNY', '数币', '数币钱包'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.yunshanfu',
    canonicalKey: 'builtin:pay.yunshanfu',
    assetPath: 'assets/icons/yunshanfu.svg',
    displayName: '云闪付',
    defaultColorHex: '#3366CC',
    insetFraction: 0.14,
    category: 'payment',
    aliases: <String>['银联云闪付', 'Yunshanfu'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.unionpay',
    canonicalKey: 'unionpay',
    assetPath: 'assets/icons/unionpay.svg',
    displayName: '银联',
    defaultColorHex: '#ED171F',
    insetFraction: 0.15,
    category: 'payment',
    aliases: <String>['中国银联', 'UnionPay', '银联卡'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.paypal',
    canonicalKey: 'paypal_intl',
    assetPath: 'assets/icons/paypal.svg',
    displayName: 'PayPal',
    defaultColorHex: '#179BD7',
    insetFraction: 0.15,
    category: 'payment',
    aliases: <String>['paypal', '贝宝', '跨境户'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.jd',
    canonicalKey: 'builtin:pay.jd',
    assetPath: 'assets/icons/jd.svg',
    displayName: '京东',
    defaultColorHex: '#FF1010',
    insetFraction: 0.16,
    category: 'payment',
    aliases: <String>['京东金融', '京东钱包', '京东小金库', 'JD'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.meituan',
    canonicalKey: 'builtin:pay.meituan',
    assetPath: 'assets/icons/meituan.svg',
    displayName: '美团',
    defaultColorHex: '#FF8E12',
    insetFraction: 0.15,
    category: 'payment',
    aliases: <String>['美团钱包', '美团生活费', 'Meituan'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.visa',
    canonicalKey: 'builtin:pay.visa',
    assetPath: 'assets/icons/visa.svg',
    displayName: 'Visa',
    defaultColorHex: '#1A1F71',
    insetFraction: 0.14,
    category: 'payment',
    aliases: <String>['VISA', 'Visa卡', '维萨', '威士', '威士卡'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:pay.mastercard',
    canonicalKey: 'builtin:pay.mastercard',
    assetPath: 'assets/icons/mastercard.svg',
    displayName: 'Mastercard',
    defaultColorHex: '#EB001B',
    insetFraction: 0.15,
    category: 'payment',
    aliases: <String>['万事达', '万事达卡', '万事顺', '万事网联', 'MasterCard', 'Maestro'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:social.douyin',
    canonicalKey: 'builtin:social.douyin',
    assetPath: 'assets/icons/social/douyin.svg',
    displayName: '抖音钱包',
    defaultColorHex: '#111827',
    insetFraction: 0.22,
    category: 'social',
    aliases: <String>['抖音', '抖音支付', '抖音零钱', 'TikTok', 'douyin'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:social.xiaohongshu',
    canonicalKey: 'builtin:social.xiaohongshu',
    assetPath: 'assets/icons/social/xiaohongshu.svg',
    displayName: '小红书',
    defaultColorHex: '#FF2442',
    insetFraction: 0.20,
    category: 'social',
    aliases: <String>['小红书钱包', 'RED', 'xiaohongshu'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:social.github',
    canonicalKey: 'builtin:social.github',
    assetPath: 'assets/icons/social/github.svg',
    displayName: 'GitHub',
    defaultColorHex: '#24292F',
    insetFraction: 0.18,
    category: 'social',
    aliases: <String>['github', '开发者赞助'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:social.telegram',
    canonicalKey: 'builtin:social.telegram',
    assetPath: 'assets/icons/social/telegram.svg',
    displayName: 'Telegram',
    defaultColorHex: '#26A5E4',
    insetFraction: 0.14,
    category: 'social',
    aliases: <String>['telegram', 'tg', '电报钱包'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.cash',
    canonicalKey: 'builtin:type.cash',
    assetPath: 'assets/icons/cash.svg',
    displayName: '现钞票据',
    defaultColorHex: '#FF9800',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['现金', '纸币', 'cash'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.bank_card',
    canonicalKey: 'builtin:type.bank_card',
    assetPath: 'assets/icons/bank_card.svg',
    displayName: '储蓄卡面',
    defaultColorHex: '#1890FF',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['银行卡', '借记卡', '储蓄卡'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.credit_card',
    canonicalKey: 'builtin:type.credit_card',
    assetPath: 'assets/icons/credit_card.svg',
    displayName: '信用卡面',
    defaultColorHex: '#9C27B0',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['信用卡', '贷记卡'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.investment',
    canonicalKey: 'builtin:type.investment',
    assetPath: 'assets/icons/investment.svg',
    displayName: '投资理财',
    defaultColorHex: '#FF9800',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['投资', '理财', '股票', '基金'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.insurance',
    canonicalKey: 'builtin:type.insurance',
    assetPath: 'assets/icons/insurance.svg',
    displayName: '保险保单',
    defaultColorHex: '#4CAF50',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['保险', '保单'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.social_fund',
    canonicalKey: 'builtin:type.social_fund',
    assetPath: 'assets/icons/social_fund.svg',
    displayName: '社保公积金',
    defaultColorHex: '#3F51B5',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['社保', '公积金', '医保'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.real_estate',
    canonicalKey: 'builtin:type.real_estate',
    assetPath: 'assets/icons/real_estate.svg',
    displayName: '房产置业',
    defaultColorHex: '#795548',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['房产', '不动产', '房屋'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.vehicle',
    canonicalKey: 'builtin:type.vehicle',
    assetPath: 'assets/icons/vehicle.svg',
    displayName: '车辆座驾',
    defaultColorHex: '#607D8B',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['车辆', '汽车', '车产'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.loan',
    canonicalKey: 'builtin:type.loan',
    assetPath: 'assets/icons/loan.svg',
    displayName: '贷款负债',
    defaultColorHex: '#E91E63',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['贷款', '房贷', '车贷'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.receivable',
    canonicalKey: 'builtin:type.receivable',
    assetPath: 'assets/icons/receivable.svg',
    displayName: '应收票据',
    defaultColorHex: '#009688',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['应收', '待报销'],
  ),
  ExtraVectorIconSpec(
    reference: 'builtin:type.other_account',
    canonicalKey: 'builtin:type.other_account',
    assetPath: 'assets/icons/other_account.svg',
    displayName: '通用卡包',
    defaultColorHex: '#607D8B',
    insetFraction: 0.16,
    category: 'type',
    aliases: <String>['卡包', '其他账户'],
  ),
];

final Map<String, ExtraVectorIconSpec> _extraVectorByKey =
    <String, ExtraVectorIconSpec>{
      for (final spec in extraVectorIconCatalog) ...{
        spec.reference: spec,
        spec.canonicalKey: spec,
      },
    };

/// Resolves any bundled SVG icon (`builtin:bank.*`, `builtin:bank-icon.*`,
/// `builtin:pay.*`, `builtin:social.*`, `builtin:type.*`, `'wechat_pay'`,
/// `'alipay'`) to its vector rendering metadata.
({
  String canonicalKey,
  String assetPath,
  String displayName,
  String defaultColorHex,
  double insetFraction,
})?
resolveBundledVectorIcon(String? rawKey) {
  if (rawKey == null) return null;
  final trimmed = rawKey.trim();
  if (trimmed.isEmpty) return null;

  final extra = _extraVectorByKey[trimmed];
  if (extra != null) {
    return (
      canonicalKey: extra.canonicalKey,
      assetPath: extra.assetPath,
      displayName: extra.displayName,
      defaultColorHex: extra.defaultColorHex,
      insetFraction: extra.insetFraction,
    );
  }

  final bank = BankIconCatalog.bundled.descriptorFor(trimmed);
  if (bank != null) {
    return (
      canonicalKey: bank.reference,
      assetPath: bank.assetPath,
      displayName: bank.displayName,
      defaultColorHex: bank.defaultColorHex,
      insetFraction: 0.05,
    );
  }
  return null;
}

/// Result of smart institution auto-matching on an account or bank-card name.
final class InstitutionAutoMatch {
  const InstitutionAutoMatch({
    required this.iconKey,
    required this.colorHex,
    required this.displayName,
    required this.svgAssetPath,
  });

  final String iconKey;
  final String colorHex;
  final String displayName;
  final String svgAssetPath;
}

/// Ordered unambiguous CJK bank keyword table across all 210 calibrated bundled
/// banks (19 `builtin:bank.*` national commercial banks + 191
/// `builtin:bank-icon.*` policy, city-commercial, rural-commercial, and
/// foreign/HK/Macau/TW banks). Superstring institution names always precede
/// shorter substring keywords (e.g. `法国兴业银行` before `兴业银行`).
const List<(String, List<String>)> calibratedBankCjkKeywords =
    _reviewedBankCjkKeywords;

const List<(String, List<String>)>
_reviewedBankCjkKeywords = <(String, List<String>)>[
  // Superstring foreign name containing '兴业银行' / '法国兴业' must precede CIB.
  ('builtin:bank-icon.societegenerale', <String>['法国兴业银行', '法国兴业', '法兴银行']),

  // 19 national / major commercial banks (`builtin:bank.*`)
  (
    'builtin:bank.psbc',
    <String>[
      '中国邮政储蓄银行',
      '邮政储蓄银行',
      '邮政储蓄',
      '邮政银行',
      '邮储银行',
      '中邮银行',
      '邮政绿卡',
      '中邮储',
      '邮储',
    ],
  ),
  (
    'builtin:bank.spdb',
    <String>['上海浦东发展银行', '浦东发展银行', '上海浦发银行', '浦发银行', '浦东银行', '浦大喜奔', '浦发'],
  ),
  (
    'builtin:bank.icbc',
    <String>[
      '中国工商银行',
      '工商银行',
      '工银e生活',
      '工银亚洲',
      '工银澳门',
      '牡丹灵通卡',
      '牡丹白金卡',
      '牡丹信用卡',
      '宇宙行',
      '工行',
      '牡丹卡',
    ],
  ),
  ('builtin:bank.ccb', <String>['中国建设银行', '建设银行', '建行生活', '龙支付', '建银亚洲', '建行']),
  ('builtin:bank.abc', <String>['中国农业银行', '农业银行', '农行']),
  ('builtin:bank.bocom', <String>['中国交通银行', '交通银行', '交银香港', '买单吧', '交行']),
  ('builtin:bank.cmbc', <String>['中国民生银行', '民生银行', '全民生活', '民生']),
  ('builtin:bank.ceb', <String>['中国光大银行', '光大银行', '阳光惠生活', '光大']),
  ('builtin:bank.cgb', <String>['广东发展银行', '广发银行', '发现精彩', '广发']),
  (
    'builtin:bank.boc',
    <String>['中国银行', '中银香港', '香港中银', '中银澳门', '澳门中银', '缤纷生活', '中行'],
  ),
  ('builtin:bank.cmb', <String>['招商银行', '掌上生活', '招行', '招商']),
  ('builtin:bank.citic', <String>['中国中信银行', '中信银行', '信银国际', '动卡空间', '中信']),
  ('builtin:bank.cib', <String>['兴业银行', '兴业生活', '寰宇人生', '好兴动', '兴业']),
  ('builtin:bank.pingan', <String>['平安口袋银行', '深圳发展银行', '平安银行', '平安口袋', '深发展']),
  ('builtin:bank.hxb', <String>['华夏银行', '华彩生活', '华夏']),
  ('builtin:bank.czbank', <String>['浙商银行', '浙商']),
  ('builtin:bank.bohai', <String>['渤海银行', '渤海']),
  ('builtin:bank.hengfeng', <String>['恒丰银行', '恒丰']),
  ('builtin:bank.zabank', <String>['众安银行', '众安']),

  // Policy, housing-savings & corporate finance institutions
  ('builtin:bank-icon.cdb', <String>['国家开发银行', '国开行']),
  ('builtin:bank-icon.eximbank', <String>['中国进出口银行', '进出口银行', '进出口行']),
  ('builtin:bank-icon.sgb', <String>['中德住房储蓄银行', '中德银行']),
  ('builtin:bank-icon.norincogroup', <String>['兵器工业财务', '兵器财务']),

  // Municipalities (Shanghai / Beijing / Tianjin / Chongqing)
  ('builtin:bank-icon.srcb', <String>['上海农村商业银行', '上海农商', '沪农商']),
  ('builtin:bank-icon.bosc', <String>['上海银行', '上银美好生活']),
  ('builtin:bank-icon.bjrcb', <String>['北京农村商业银行', '北京农商', '京农商']),
  (
    'builtin:bank-icon.bankofbeijing',
    <String>['北京银行', '北京市商业银行', '北京商业银行', '掌上京彩'],
  ),
  (
    'builtin:bank-icon.tjbhb',
    <String>['天津滨海农村商业银行', '滨海农村商业银行', '天津滨海农商', '滨海农商'],
  ),
  ('builtin:bank-icon.trcbank', <String>['天津农村商业银行', '天津农商', '津农商']),
  ('builtin:bank-icon.bankoftianjin', <String>['天津银行', '天津市商业银行', '天津商业银行']),
  ('builtin:bank-icon.cqrcb', <String>['重庆农村商业银行', '重庆农商', '渝农商']),
  ('builtin:bank-icon.ccqtgb', <String>['重庆三峡银行', '三峡银行']),
  ('builtin:bank-icon.cqcbank', <String>['重庆银行', '重庆市商业银行', '重庆商业银行']),

  // Jiangsu city & rural commercial banks
  ('builtin:bank-icon.cjccb', <String>['江苏长江商业银行', '长江商业银行', '长江商行', '长江银行']),
  (
    'builtin:bank-icon.syrcb',
    <String>['江苏射阳农村商业银行', '射阳农村商业银行', '江苏射阳农商', '射阳农商'],
  ),
  (
    'builtin:bank-icon.jjbank',
    <String>['江苏靖江农村商业银行', '靖江农村商业银行', '江苏靖江农商', '靖江农商'],
  ),
  (
    'builtin:bank-icon.jrnsh',
    <String>['江苏句容农村商业银行', '句容农村商业银行', '江苏句容农商', '句容农商'],
  ),
  (
    'builtin:bank-icon.jsyxrcb',
    <String>['江苏宜兴农村商业银行', '宜兴农村商业银行', '江苏宜兴农商', '宜兴农商'],
  ),
  (
    'builtin:bank-icon.jhrcbank',
    <String>['江苏建湖农村商业银行', '建湖农村商业银行', '江苏建湖农商', '建湖农商'],
  ),
  (
    'builtin:bank-icon.xynsh',
    <String>['江苏新沂农村商业银行', '新沂农村商业银行', '江苏新沂农商', '新沂农商'],
  ),
  (
    'builtin:bank-icon.lygdfrcb',
    <String>['连云港东方农村商业银行', '东方农村商业银行', '连云港东方农商', '东方农商'],
  ),
  (
    'builtin:bank-icon.csrcbank',
    <String>['江苏常熟农村商业银行', '常熟农村商业银行', '常熟农商', '常熟银行', '常农商'],
  ),
  ('builtin:bank-icon.wrcb', <String>['无锡农村商业银行', '无锡农商', '无锡银行', '锡农商']),
  (
    'builtin:bank-icon.jybank',
    <String>['江苏江阴农村商业银行', '江阴农村商业银行', '江阴农商', '江阴银行'],
  ),
  (
    'builtin:bank-icon.ksrcb',
    <String>['江苏昆山农村商业银行', '昆山农村商业银行', '昆山农商', '昆农商'],
  ),
  (
    'builtin:bank-icon.jnbank',
    <String>['江苏江南农村商业银行', '江南农村商业银行', '江苏江南农商', '江南农商', '江南银行'],
  ),
  ('builtin:bank-icon.jsbchina', <String>['江苏银行']),
  ('builtin:bank-icon.njcb', <String>['南京银行', '南京市商业银行', '南京商业银行', '你好银行']),
  (
    'builtin:bank-icon.suzhoubank',
    <String>['苏州银行', '江苏东吴农村商业银行', '东吴农村商业银行', '东吴农商'],
  ),

  // Zhejiang city & rural commercial banks / provincial credit union
  ('builtin:bank-icon.czcb', <String>['浙江稠州商业银行', '稠州商业银行', '稠州商行', '稠州银行']),
  (
    'builtin:bank-icon.mintaibank',
    <String>['浙江民泰商业银行', '浙江民泰商行', '民泰商业银行', '民泰商行', '民泰银行'],
  ),
  ('builtin:bank-icon.zjtlcb', <String>['浙江泰隆商业银行', '泰隆商业银行', '泰隆商行', '泰隆银行']),
  (
    'builtin:bank-icon.zj96596',
    <String>[
      '浙江农村商业联合银行',
      '浙江农商联合银行',
      '浙江农村信用社联合社',
      '浙江省农村信用社',
      '浙江农村信用社',
      '浙江农信社',
      '浙江农商',
      '浙江农信',
      '浙农信',
      '浙农商',
      '丰收信用卡',
      '丰收储蓄卡',
      '丰收借记卡',
      '丰收贷记卡',
      '丰收互联',
      '丰收卡',
    ],
  ),
  (
    'builtin:bank-icon.lqrcb',
    <String>['浙江台州路桥农村商业银行', '台州路桥农商', '路桥农村商业银行', '路桥农村合作银行', '路桥农商', '路桥农合'],
  ),
  ('builtin:bank-icon.ncbank', <String>['宁波通商银行', '宁波通商', '通商银行']),
  ('builtin:bank-icon.nbcb', <String>['宁波银行', '宁波市商业银行', '宁波商业银行']),
  (
    'builtin:bank-icon.urcb',
    <String>['杭州联合农村商业银行', '杭州联合银行', '杭州联合农商', '杭州联合', '杭联银行'],
  ),
  ('builtin:bank-icon.hzbank', <String>['杭州银行', '杭州市商业银行', '杭州商业银行']),
  ('builtin:bank-icon.wzcb', <String>['温州银行', '温州市商业银行', '温州商业银行']),
  ('builtin:bank-icon.sxccb', <String>['绍兴银行', '绍兴市商业银行', '绍兴商业银行']),
  ('builtin:bank-icon.jhccb', <String>['金华银行', '金华市商业银行', '金华商业银行']),
  ('builtin:bank-icon.hzccb', <String>['湖州银行', '湖州市商业银行', '湖州商业银行']),

  // Guangdong city & rural commercial banks
  ('builtin:bank-icon.ghbank', <String>['广东华兴银行', '华兴银行', '汕头市商业银行', '汕头商业银行']),
  (
    'builtin:bank-icon.gdnybank',
    <String>['广东南粤银行', '南粤银行', '湛江市商业银行', '湛江商业银行'],
  ),
  (
    'builtin:bank-icon.grcbank',
    <String>['广州农村商业银行', '广东农村商业银行', '广州农商', '广东农商', '穗农商'],
  ),
  ('builtin:bank-icon.gzcb', <String>['广州银行', '广州市商业银行', '广州商业银行']),
  ('builtin:bank-icon.crbank', <String>['珠海华润银行', '华润银行', '珠海市商业银行', '珠海商业银行']),
  ('builtin:bank-icon.zhnsb', <String>['珠海农村商业银行', '珠海农商']),
  ('builtin:bank-icon.drcbank', <String>['东莞农村商业银行', '东莞农商', '莞农商']),
  ('builtin:bank-icon.dongguanbank', <String>['东莞银行', '东莞市商业银行', '东莞商业银行']),
  (
    'builtin:bank-icon.sdebank',
    <String>['佛山顺德农村商业银行', '顺德农村商业银行', '佛山顺德农商', '顺德农商', '顺农商'],
  ),
  (
    'builtin:bank-icon.nanhaibank',
    <String>['佛山南海农村商业银行', '南海农村商业银行', '佛山南海农商', '南海农商'],
  ),
  ('builtin:bank-icon.foshanbank', <String>['佛山农村商业银行', '佛山农商']),
  ('builtin:bank-icon.zsebank', <String>['中山农村商业银行', '中山农商']),
  ('builtin:bank-icon.hznsyh', <String>['惠州农村商业银行', '惠州农商']),
  ('builtin:bank-icon.jmrcb', <String>['江门农村商业银行', '江门农商']),
  ('builtin:bank-icon.qingbank', <String>['清远农村商业银行', '清远农商']),

  // Shandong city commercial banks & provincial rural credit union
  (
    'builtin:bank-icon.sdnxs',
    <String>[
      '山东农村商业联合银行',
      '山东省农村信用社联合社',
      '山东农商联合银行',
      '山东省农村信用社',
      '山东农村信用社',
      '山东农信社',
      '山东农商',
      '山东农信',
      '鲁农信',
      '鲁农商',
    ],
  ),
  ('builtin:bank-icon.qdccb', <String>['青岛银行', '青岛市商业银行', '青岛商业银行']),
  ('builtin:bank-icon.qlbchina', <String>['齐鲁银行', '济南市商业银行', '济南商业银行']),
  ('builtin:bank-icon.qsbank', <String>['齐商银行', '淄博市商业银行', '淄博商业银行']),
  ('builtin:bank-icon.bankwf', <String>['潍坊银行', '潍坊市商业银行', '潍坊商业银行']),
  ('builtin:bank-icon.yantaibank', <String>['烟台银行', '烟台市商业银行', '烟台商业银行']),
  ('builtin:bank-icon.bankofrizhao', <String>['日照银行', '日照市商业银行', '日照商业银行']),
  ('builtin:bank-icon.lsbchina', <String>['临商银行', '临沂市商业银行', '临沂商业银行']),
  ('builtin:bank-icon.jn-bank', <String>['济宁银行', '济宁市商业银行', '济宁商业银行']),
  ('builtin:bank-icon.taccb', <String>['泰安银行', '泰安市商业银行', '泰安商业银行']),
  ('builtin:bank-icon.lsbankchina', <String>['莱商银行', '莱芜市商业银行', '莱芜商业银行']),
  ('builtin:bank-icon.dyccb', <String>['东营银行', '东营市商业银行', '东营商业银行']),
  ('builtin:bank-icon.dzbchina', <String>['德州银行', '德州市商业银行', '德州商业银行']),
  ('builtin:bank-icon.zaozhuangbank', <String>['枣庄银行', '枣庄市商业银行', '枣庄商业银行']),

  // Fujian city commercial banks
  ('builtin:bank-icon.xib', <String>['厦门国际银行', '厦国银']),
  ('builtin:bank-icon.xmbankonline', <String>['厦门银行', '厦门市商业银行', '厦门商业银行']),
  (
    'builtin:bank-icon.fjhxbank',
    <String>['福建海峡银行', '海峡银行', '福州市商业银行', '福州商业银行'],
  ),
  ('builtin:bank-icon.qzccbank', <String>['泉州银行', '泉州市商业银行', '泉州商业银行']),

  // Central China (Anhui / Jiangxi / Hubei / Hunan / Henan)
  ('builtin:bank-icon.hsbank', <String>['徽商银行']),
  (
    'builtin:bank-icon.hfrcbc',
    <String>['合肥科技农村商业银行', '合肥农村商业银行', '合肥科技农商', '合肥农商'],
  ),
  ('builtin:bank-icon.masrcb', <String>['马鞍山农村商业银行', '马鞍山农商']),
  (
    'builtin:bank-icon.scnhh',
    <String>['安徽舒城农村商业银行', '舒城农村商业银行', '安徽舒城农商', '舒城农商'],
  ),
  ('builtin:bank-icon.jx-bank', <String>['江西银行', '南昌银行']),
  ('builtin:bank-icon.jjccb', <String>['九江银行', '九江市商业银行']),
  ('builtin:bank-icon.gzccb', <String>['赣州银行', '赣州市商业银行']),
  ('builtin:bank-icon.srbank', <String>['上饶银行', '上饶市商业银行']),
  ('builtin:bank-icon.z-bank', <String>['武汉众邦银行', '众邦银行', '众邦']),
  ('builtin:bank-icon.whrcbank', <String>['武汉农村商业银行', '武汉农商', '汉农商']),
  ('builtin:bank-icon.hkbchina', <String>['汉口银行', '武汉市商业银行', '武汉商业银行']),
  ('builtin:bank-icon.hubeibank', <String>['湖北银行']),
  ('builtin:bank-icon.cscb', <String>['长沙银行', '长沙市商业银行', '长沙商业银行', '快乐e行']),
  ('builtin:bank-icon.hrxjbank', <String>['华融湘江银行', '华融湘江', '湘江银行']),
  ('builtin:bank-icon.csxbank', <String>['湖南三湘银行', '三湘银行']),
  (
    'builtin:bank-icon.hnnxs',
    <String>[
      '湖南农村商业联合银行',
      '湖南农商联合银行',
      '湖南省农村信用社联合社',
      '湖南省农村信用社',
      '湖南农村信用社',
      '湖南农信社',
      '湖南农商',
      '湖南农信',
      '湘农信',
      '湘农商',
    ],
  ),
  ('builtin:bank-icon.zybank', <String>['中原银行']),
  ('builtin:bank-icon.zzbank', <String>['郑州银行', '郑州市商业银行', '郑州商业银行']),
  ('builtin:bank-icon.luoyang-szgold', <String>['洛阳银行', '洛阳市商业银行', '洛阳商业银行']),

  // North & Northeast China
  ('builtin:bank-icon.hebbank', <String>['河北银行', '石家庄市商业银行', '石家庄商业银行']),
  ('builtin:bank-icon.ts-bank', <String>['唐山银行', '唐山市商业银行', '唐山商业银行']),
  ('builtin:bank-icon.hdcb', <String>['邯郸银行', '邯郸市商业银行', '邯郸商业银行']),
  ('builtin:bank-icon.bd-bank', <String>['保定银行', '保定市商业银行', '保定商业银行']),
  ('builtin:bank-icon.bankcz', <String>['沧州银行', '沧州市商业银行', '沧州商业银行']),
  ('builtin:bank-icon.lccb', <String>['廊坊银行', '廊坊市商业银行', '廊坊商业银行']),
  ('builtin:bank-icon.chengdebank', <String>['承德银行', '承德市商业银行', '承德商业银行']),
  ('builtin:bank-icon.qhdbank', <String>['秦皇岛银行', '秦皇岛市商业银行', '秦皇岛商业银行']),
  ('builtin:bank-icon.jshbank', <String>['晋商银行', '太原市商业银行', '太原商业银行']),
  ('builtin:bank-icon.ordosbank', <String>['鄂尔多斯银行', '鄂尔多斯市商业银行', '鄂尔多斯商业银行']),
  ('builtin:bank-icon.wuhaicb', <String>['乌海银行', '乌海市商业银行', '乌海商业银行']),
  ('builtin:bank-icon.shengjingbank', <String>['盛京银行', '沈阳市商业银行', '沈阳商业银行']),
  ('builtin:bank-icon.bankofdl', <String>['大连银行', '大连市商业银行', '大连商业银行']),
  ('builtin:bank-icon.jinzhoubank', <String>['锦州银行', '锦州市商业银行']),
  ('builtin:bank-icon.bankofas', <String>['鞍山银行', '鞍山市商业银行']),
  ('builtin:bank-icon.bankoffs', <String>['抚顺银行', '抚顺市商业银行']),
  ('builtin:bank-icon.fuxinbank', <String>['阜新银行', '阜新市商业银行']),
  ('builtin:bank-icon.bankofyk', <String>['营口银行', '营口市商业银行']),
  ('builtin:bank-icon.bankofpj', <String>['盘锦银行', '盘锦市商业银行']),
  ('builtin:bank-icon.bankofhld', <String>['葫芦岛银行', '葫芦岛市商业银行']),
  ('builtin:bank-icon.dandongbank', <String>['丹东银行', '丹东市商业银行']),
  ('builtin:bank-icon.bankoftieling', <String>['铁岭银行', '铁岭市商业银行']),
  ('builtin:bank-icon.cycb', <String>['朝阳银行', '朝阳市商业银行']),
  (
    'builtin:bank-icon.jtnsh',
    <String>['吉林九台农村商业银行', '九台农村商业银行', '吉林九台农商', '九台农商'],
  ),
  ('builtin:bank-icon.jlbank', <String>['吉林银行']),
  ('builtin:bank-icon.hrbb', <String>['哈尔滨银行', '哈尔滨市商业银行', '哈尔滨商业银行']),
  ('builtin:bank-icon.lj-bank', <String>['龙江银行']),

  // Southwest & Northwest China
  ('builtin:bank-icon.bocd', <String>['成都银行', '成都市商业银行', '成都商业银行']),
  ('builtin:bank-icon.tf', <String>['四川天府银行', '天府银行', '南充市商业银行', '南充商业银行']),
  ('builtin:bank-icon.lzccb', <String>['泸州银行', '泸州市商业银行', '泸州商业银行']),
  ('builtin:bank-icon.mycc', <String>['绵阳市商业银行', '绵阳商业银行', '绵阳商行', '绵阳银行']),
  ('builtin:bank-icon.lsccb', <String>['乐山市商业银行', '乐山商业银行', '乐山商行', '乐山银行']),
  ('builtin:bank-icon.zgbank', <String>['自贡银行', '自贡市商业银行', '自贡商业银行']),
  ('builtin:bank-icon.dzccb', <String>['达州银行', '达州市商业银行', '达州商业银行']),
  ('builtin:bank-icon.snccb', <String>['遂宁银行', '遂宁市商业银行', '遂宁商业银行']),
  ('builtin:bank-icon.fudian', <String>['富滇银行', '昆明市商业银行', '昆明商业银行']),
  ('builtin:bank-icon.qjccb', <String>['曲靖市商业银行', '曲靖商业银行', '曲靖商行', '曲靖银行']),
  ('builtin:bank-icon.bankgy', <String>['贵阳银行', '贵阳市商业银行', '贵阳商业银行']),
  ('builtin:bank-icon.bgzchina', <String>['贵州银行']),
  (
    'builtin:bank-icon.bankofbbg',
    <String>['广西北部湾银行', '北部湾银行', '南宁市商业银行', '南宁商业银行'],
  ),
  ('builtin:bank-icon.guilinbank', <String>['桂林银行', '桂林市商业银行', '桂林商业银行']),
  ('builtin:bank-icon.bolz', <String>['柳州银行', '柳州市商业银行', '柳州商业银行']),
  (
    'builtin:bank-icon.gx966888',
    <String>[
      '广西农村商业联合银行',
      '广西农商联合银行',
      '广西壮族自治区农村信用社',
      '广西农村信用社',
      '广西农信社',
      '广西农商',
      '广西农信',
      '桂农信',
      '桂农商',
      '桂盛信用卡',
      '桂盛储蓄卡',
      '桂盛借记卡',
      '桂盛卡',
    ],
  ),
  ('builtin:bank-icon.xacbank', <String>['西安银行', '西安市商业银行', '西安商业银行']),
  ('builtin:bank-icon.ccabchina', <String>['长安银行']),
  ('builtin:bank-icon.lzbank', <String>['兰州银行', '兰州市商业银行', '兰州商业银行']),
  ('builtin:bank-icon.gsbankchina', <String>['甘肃银行']),
  ('builtin:bank-icon.bankqh', <String>['青海银行', '西宁市商业银行', '西宁商业银行']),
  ('builtin:bank-icon.bankofnx', <String>['宁夏银行', '银川市商业银行', '银川商业银行']),
  ('builtin:bank-icon.szsccb', <String>['石嘴山银行', '石嘴山市商业银行', '石嘴山商业银行']),
  (
    'builtin:bank-icon.bankyellowriver',
    <String>['宁夏黄河农村商业银行', '黄河农村商业银行', '宁夏黄河农商', '黄河农商'],
  ),
  ('builtin:bank-icon.klb', <String>['昆仑银行', '克拉玛依市商业银行', '克拉玛依商业银行']),
  ('builtin:bank-icon.uccb', <String>['乌鲁木齐市商业银行', '乌鲁木齐商业银行', '乌鲁木齐银行']),
  ('builtin:bank-icon.xjkccb', <String>['库尔勒市商业银行', '库尔勒商业银行', '库尔勒银行']),
  ('builtin:bank-icon.bohuihe', <String>['新疆汇和银行', '汇和银行']),

  // Foreign, Hong Kong, Macau & Taiwan banks
  (
    'builtin:bank-icon.mufg',
    <String>['三菱东京日联银行', '三菱日联银行', '东京三菱银行', '三菱银行', '三菱日联'],
  ),
  ('builtin:bank-icon.megabank', <String>['兆丰国际商业银行', '兆丰商银', '兆丰银行']),
  (
    'builtin:bank-icon.tcb-bank',
    <String>['合作金库商业银行', '合作金库银行', '合作金库', '合库银行'],
  ),
  ('builtin:bank-icon.firstbank', <String>['台湾第一银行', '第一商业银行', '第一银行']),
  ('builtin:bank-icon.o-bank', <String>['王道商业银行', '王道银行']),
  ('builtin:bank-icon.cathaybk', <String>['国泰世华商业银行', '国泰世华银行', '国泰世华']),
  (
    'builtin:bank-icon.fubonchina',
    <String>['富邦华一银行', '台北富邦银行', '富邦华一', '富邦银行'],
  ),
  ('builtin:bank-icon.sinopac', <String>['永丰商业银行', '永丰银行']),
  (
    'builtin:bank-icon.ncbchina',
    <String>['南洋商业银行', '南洋商业', '南洋商行', '南商中国', '南商银行'],
  ),
  ('builtin:bank-icon.cmbcn', <String>['华商银行']),
  ('builtin:bank-icon.zxbk', <String>['上海国际集团正信银行', '正信银行']),
  ('builtin:bank-icon.hangseng', <String>['恒生中国', '恒生银行']),
  (
    'builtin:bank-icon.hsbc',
    <String>['香港上海汇丰银行', '汇丰中国', '香港汇丰', '汇丰银行', '汇丰'],
  ),
  ('builtin:bank-icon.sc', <String>['渣打中国', '渣打银行', '渣打']),
  ('builtin:bank-icon.citibank', <String>['花旗中国', '花旗银行', '花旗']),
  ('builtin:bank-icon.hkbea', <String>['东亚中国', '东亚银行']),
  ('builtin:bank-icon.dbs', <String>['星展中国', '星展银行', '星展']),
  ('builtin:bank-icon.ocbc', <String>['华侨永亨银行', '华侨永亨', '华侨银行']),
  ('builtin:bank-icon.uobchina', <String>['大华中国', '大华银行']),
  ('builtin:bank-icon.dahsing', <String>['大新银行']),
  ('builtin:bank-icon.bcm', <String>['澳门商业银行']),
  ('builtin:bank-icon.eastwestbank', <String>['华美银行']),
  ('builtin:bank-icon.bankofamerica', <String>['美国银行']),
  ('builtin:bank-icon.jpmorganchina', <String>['摩根大通银行', '摩根大通']),
  ('builtin:bank-icon.ubs', <String>['瑞士联合银行', '瑞士银行']),
  ('builtin:bank-icon.barclays', <String>['巴克莱银行', '巴克莱']),
  ('builtin:bank-icon.chinadb', <String>['德意志银行']),
  ('builtin:bank-icon.abnamro', <String>['荷兰银行']),
  ('builtin:bank-icon.rbcroyalbank', <String>['加拿大皇家银行']),
  ('builtin:bank-icon.scotiabank', <String>['加拿大丰业银行', '丰业银行']),
  ('builtin:bank-icon.bmo', <String>['蒙特利尔银行', '满地可银行']),
  ('builtin:bank-icon.anz', <String>['澳新银行']),
  ('builtin:bank-icon.maybank', <String>['马来亚银行']),
  ('builtin:bank-icon.bangkokbank', <String>['盘谷银行']),
  ('builtin:bank-icon.boy', <String>['横滨银行']),
  ('builtin:bank-icon.meigin', <String>['名古屋银行']),
  ('builtin:bank-icon.yamaguchibank', <String>['山口银行']),
  ('builtin:bank-icon.hanabank', <String>['韩亚银行']),
  ('builtin:bank-icon.kbstarchina', <String>['韩国国民银行', 'KB国民银行']),
  ('builtin:bank-icon.ibk', <String>['韩国企业银行']),
];

const Map<String, String> _bankYinLeftTrapChars = <String, String>{
  '工银': '手员加精军化电木施打',
  '农银': '三惠助务神菜果茶棉',
  '中银': '晋汉巴榆阆扬吴华高初空',
  '建银': '福党团基违城铁中电能',
  '交银': '轨社成立杂',
  '邮银': '集电北南西重',
  '招银': '校社统秋春扩连大妙高',
  '信银': '农微电通征失守诚置海百安建工网韩国华大立宜亚长泰金融恒',
  '兴银': '振嘉绍宜泰长德大新华高复科万中永东海吴黄王',
  '浦银': '黄杨青周江合漳霞洛新利',
  '民银': '便富市全农居国回移裕惠利平牧渔',
  '光银': '阳星极时风紫曙荣激灯月日寿明三五金银珠蓝绿红白高反闪流观晨宏海瑶',
  '平银': '太和水公天昌延南四开恩饶武漳安康梁高原富兴西遂邹茌东乐',
  '浙银': '江',
  '苏银': '姑复流紫克江',
  '北银': '河湖东西华苏江台城皖粤闽陕川赣豫鲁淮',
  '上银': '网掌线云码卡账手身车桌路街马顶边面早晚夜太皇至以向楼山水江湖天地世心',
  '宁银': '苏济西南安康海江长辽咸怀休万普兴大武伊会静正华富广绥新常冕遂抚昌镇威周寿泰建清李乡晋保定东阜天',
  '南银': '湖河云海济岭华皖苏闽城江东西淮渭陕川赣粤鲁豫山陇黔甘藏台越指终',
  '杭银': '余苏',
  '徽银': '安国校党团会军警',
  '青银': '年踏长常丹沥刺知愤天藏铁淤杀',
  '哈银': '嘻哈笑齐',
  '重银': '庄稳双九严尊隆繁沉贵珍慎注侧偏超体净毛承举失减',
  '厦银': '大商广高楼',
  '瑞银': '华祥奇迈恒国嘉福南联金海投',
  '德银': '顺承宁常景品美明高凯道功恩英建广旌望怀绥保隆贵喜肯麦',
  '美银': '华完精优欧拉北南医物审赞甜鲜秀壮集康天创',
};

RegExp _buildGuardedBankYinPattern(String stem) {
  final leftChars = _bankYinLeftTrapChars[stem] ?? '';
  final leftGuard = StringBuffer();
  if (leftChars.isNotEmpty) {
    leftGuard.write('(?<![${RegExp.escape(leftChars)}])');
  }
  if (stem == '交银') {
    leftGuard.write('(?<!^公)(?<![^老外主]公)');
  } else if (stem == '美银') {
    leftGuard.write('(?<!^国)(?<![^美]国)');
  }
  final extraRight = switch (stem) {
    '青银' => '(?!(?:高速|铁路|公路|大桥|路|线(?!上)))',
    '瑞银' => '(?!信)',
    _ => '',
  };
  return RegExp(
    '$leftGuard${RegExp.escape(stem)}(?![行联饰器镯链戒锭条元杏幕屏河座泰川监耳])(?!保监)$extraRight',
  );
}

const Map<String, String> _bankHangLeftTrapChars = <String, String>{
  '口行': '海蛇窗汉营龙虹浦河湖港渡路门出入进户对归关风敞缺借接档街道家闸虎胸胃山村镇周市器两三四一家南北东西铁速站费叉洞谷峪滩桥湾沟水火口',
  '厦行': '大商广高楼',
  '徽行': '安国校党团会军警帽胸族班队',
  '哈行': '嘻哈笑齐',
};

RegExp _buildGuardedBankHangPattern(String stem) {
  final leftChars = _bankHangLeftTrapChars[stem] ?? '';
  final leftGuard = leftChars.isEmpty
      ? ''
      : '(?<![${RegExp.escape(leftChars)}])';
  return RegExp(
    '$leftGuard${RegExp.escape(stem)}(?![程政业李走动为车驶人列囊话头罩味碑径腔水袋音才舌气吻号令])',
  );
}

/// Official 2-character `*银` institutional brand prefixes (e.g. `工银`, `中银`,
/// `招银`, `上银`, `北银`, `宁银`, `南银`, `杭银`, `苏银`, `瑞银`, `德银`, `美银`),
/// supporting natural Chinese no-space prefixes (`个人招银信用卡`, `工资上银卡`,
/// `家庭中银储蓄卡`, `备用工银卡`, `香港瑞银储蓄户`, `美国美银储蓄卡`, `备用北银卡`)
/// while guarding both sides against lexical compound traps (`员工银行卡`,
/// `网上银行`, `线上银联卡`, `农信银`, `青银高速`, `手工银饰`, `苏宁银行`, `晋中银行`,
/// `上海华瑞银行`, `顺德银行`, `华美银行`, `国美银卡`, `瑞银信`).
final List<(String, String, RegExp)> _guardedBankYinPatterns =
    <(String, String, RegExp)>[
      for (final (ref, stem) in const <(String, String)>[
        ('builtin:bank.icbc', '工银'),
        ('builtin:bank.abc', '农银'),
        ('builtin:bank.boc', '中银'),
        ('builtin:bank.ccb', '建银'),
        ('builtin:bank.bocom', '交银'),
        ('builtin:bank.psbc', '邮银'),
        ('builtin:bank.cmb', '招银'),
        ('builtin:bank.citic', '信银'),
        ('builtin:bank.cib', '兴银'),
        ('builtin:bank.spdb', '浦银'),
        ('builtin:bank.cmbc', '民银'),
        ('builtin:bank.ceb', '光银'),
        ('builtin:bank.pingan', '平银'),
        ('builtin:bank.czbank', '浙银'),
        ('builtin:bank.bohai', '渤银'),
        ('builtin:bank-icon.jsbchina', '苏银'),
        ('builtin:bank-icon.bankofbeijing', '北银'),
        ('builtin:bank-icon.bosc', '上银'),
        ('builtin:bank-icon.nbcb', '宁银'),
        ('builtin:bank-icon.njcb', '南银'),
        ('builtin:bank-icon.hzbank', '杭银'),
        ('builtin:bank-icon.hsbank', '徽银'),
        ('builtin:bank-icon.qdccb', '青银'),
        ('builtin:bank-icon.hrbb', '哈银'),
        ('builtin:bank-icon.zzbank', '郑银'),
        ('builtin:bank-icon.cqcbank', '重银'),
        ('builtin:bank-icon.xmbankonline', '厦银'),
        ('builtin:bank-icon.ubs', '瑞银'),
        ('builtin:bank-icon.chinadb', '德银'),
        ('builtin:bank-icon.bankofamerica', '美银'),
      ])
        (ref, stem, _buildGuardedBankYinPattern(stem)),
    ];

/// Regional & policy 2-character `*行` colloquialisms (`甬行`, `厦行`, `徽行`,
/// `哈行`, `口行`), supporting Chinese no-space prefixes (`工资甬行卡`, `个人厦行卡`,
/// `备用徽行卡`) while guarding both sides against non-bank homographs such as
/// `安徽行程垫付户`, `大厦行政卡`, `海口行`, `蛇口行`, `窗口行`, or `出口行业`.
final List<(String, String, RegExp)> _guardedBankHangPatterns =
    <(String, String, RegExp)>[
      for (final (ref, stem) in const <(String, String)>[
        ('builtin:bank-icon.eximbank', '口行'),
        ('builtin:bank-icon.nbcb', '甬行'),
        ('builtin:bank-icon.xmbankonline', '厦行'),
        ('builtin:bank-icon.hsbank', '徽行'),
        ('builtin:bank-icon.hrbb', '哈行'),
      ])
        (ref, stem, _buildGuardedBankHangPattern(stem)),
    ];

const List<(String, String)> _contextualBankCjkStems = <(String, String)>[
  ('builtin:bank.icbc', '工商'),
  ('builtin:bank.ccb', '建设'),
  ('builtin:bank.abc', '农业'),
  ('builtin:bank.psbc', '邮政'),
  ('builtin:bank.pingan', '平安'),
  ('builtin:bank.bocom', '交通'),
  ('builtin:bank-icon.societegenerale', '法兴'),
  ('builtin:bank-icon.hangseng', '恒生'),
  ('builtin:bank-icon.hkbea', '东亚'),
  ('builtin:bank-icon.ocbc', '华侨'),
  ('builtin:bank-icon.uobchina', '大华'),
  ('builtin:bank-icon.ncbchina', '南商'),
  ('builtin:bank-icon.hsbank', '徽商'),
  ('builtin:bank-icon.zybank', '中原'),
  ('builtin:bank-icon.shengjingbank', '盛京'),
  ('builtin:bank-icon.jshbank', '晋商'),
  ('builtin:bank-icon.fudian', '富滇'),
  ('builtin:bank-icon.qlbchina', '齐鲁'),
  ('builtin:bank-icon.czcb', '稠州'),
  ('builtin:bank-icon.zjtlcb', '泰隆'),
  ('builtin:bank-icon.mintaibank', '民泰'),
  ('builtin:bank-icon.bankofbbg', '北部湾'),
  ('builtin:bank-icon.fjhxbank', '海峡'),
  ('builtin:bank-icon.ccqtgb', '三峡'),
  ('builtin:bank-icon.hkbchina', '汉口'),
  ('builtin:bank-icon.fubonchina', '富邦'),
  ('builtin:bank-icon.sinopac', '永丰'),
  ('builtin:bank-icon.dahsing', '大新'),
  ('builtin:bank-icon.megabank', '兆丰'),
  ('builtin:bank-icon.xib', '厦门国际'),
  ('builtin:bank-icon.crbank', '华润'),
  ('builtin:bank-icon.tcb-bank', '合库'),
  ('builtin:bank-icon.bcm', '澳门商业'),
];

const Set<String> _strictContextStemRefs = <String>{
  'builtin:bank-icon.societegenerale',
  'builtin:bank-icon.hangseng',
  'builtin:bank-icon.hkbea',
  'builtin:bank-icon.ocbc',
  'builtin:bank-icon.uobchina',
  'builtin:bank-icon.ncbchina',
  'builtin:bank-icon.hsbank',
  'builtin:bank-icon.zybank',
  'builtin:bank-icon.shengjingbank',
  'builtin:bank-icon.jshbank',
  'builtin:bank-icon.fudian',
  'builtin:bank-icon.qlbchina',
  'builtin:bank-icon.czcb',
  'builtin:bank-icon.zjtlcb',
  'builtin:bank-icon.mintaibank',
  'builtin:bank-icon.bankofbbg',
  'builtin:bank-icon.fjhxbank',
  'builtin:bank-icon.ccqtgb',
  'builtin:bank-icon.hkbchina',
  'builtin:bank-icon.fubonchina',
  'builtin:bank-icon.sinopac',
  'builtin:bank-icon.dahsing',
  'builtin:bank-icon.megabank',
  'builtin:bank-icon.xib',
  'builtin:bank-icon.crbank',
  'builtin:bank-icon.tcb-bank',
  'builtin:bank-icon.bcm',
};

final Map<String, RegExp> _guardedContextualStemPatterns = <String, RegExp>{
  'builtin:bank-icon.hangseng': RegExp(r'恒生(?!(?:电子|科技|指数|互联网|医药|制药|生物|医院))'),
  'builtin:bank-icon.hkbea': RegExp(r'东亚(?!(?:运动|旅游|大厦|酒店|药业|机械|前海))'),
  'builtin:bank-icon.ocbc': RegExp(r'华侨(?!(?:城|大学|中学|小学|医院|大厦|饭店|酒店|博物))'),
  'builtin:bank-icon.uobchina': RegExp(
    r'大华(?!(?:超市|股份|百货|集团|医院|物业|饭店|酒店|技术|科技|会计))',
  ),
  'builtin:bank-icon.ncbchina': RegExp(
    r'(?<![华济河湖云海淮渭皖苏赣闽粤川陕陇黔山江城岭东南])南商(?!业)',
  ),
  'builtin:bank-icon.hsbank': RegExp(r'徽商(?!(?:村镇|农商|集团|期货|学院|大厦))'),
  'builtin:bank-icon.zybank': RegExp(
    r'中原(?!(?:农商|农村|村镇|地产|高速|环保|传媒|内配|特钢|工学院))',
  ),
  'builtin:bank-icon.shengjingbank': RegExp(r'盛京(?!(?:医院|堂|大剧院))'),
  'builtin:bank-icon.qlbchina': RegExp(
    r'齐鲁(?!(?:农商|农村|村镇|制药|石化|高速|交通|工业|医院|晚报))',
  ),
  'builtin:bank-icon.bankofbbg': RegExp(r'北部湾(?!(?:港|航空|旅|大学|财产))'),
  'builtin:bank-icon.fjhxbank': RegExp(r'海峡(?!(?:农商|农村|村镇|股份|环保|创新|出版|传媒|都市))'),
  'builtin:bank-icon.ccqtgb': RegExp(
    r'三峡(?!(?:农商|农村|农信|村镇|能源|水利|集团|电力|旅游|大坝|大学))',
  ),
  'builtin:bank-icon.hkbchina': RegExp(r'汉口(?!(?:北|学院|二厂))'),
  'builtin:bank-icon.fubonchina': RegExp(r'富邦(?!(?:农商|村镇|股份|媒|家居|美))'),
  'builtin:bank-icon.sinopac': RegExp(r'永丰(?!(?:农商|农村|农信|村镇|余|金控|实业|基地|药业))'),
  'builtin:bank-icon.dahsing': RegExp(r'大新(?!(?:农商|农村|农信|村镇|百货|商厦|超市|公司))'),
  'builtin:bank-icon.megabank': RegExp(r'兆丰(?!(?:股份|机电|大厦))'),
  'builtin:bank-icon.crbank': RegExp(
    r'华润(?!(?:万家|置地|医药|三九|双鹤|江中|啤酒|雪花|水泥|燃气|电力|微|材料|化学|大厦|集团))',
  ),
};

const List<String> _bankingContextWords = <String>[
  '银行',
  '卡',
  '储蓄',
  '借记',
  '信用',
  '贷记',
  '存折',
  '工资',
];

const List<String> _transitCardContextWords = <String>[
  '交通卡',
  '交通大学',
  '交大',
  '公交',
  '地铁',
  '出行',
  '一卡通',
  '充值',
  '补贴',
  '校园',
  '学生',
  '饭卡',
  '食堂',
];

const List<String> _strictBankingContextWords = <String>[
  '银行',
  '储蓄',
  '借记',
  '信用',
  '贷记',
  '存折',
  '工资',
];

/// Explicit bank-issuer context words that override generic insurance,
/// brokerage, or retail prepaid card exclusions (note: bare `'卡'`, bare
/// `'联名卡'`, and bare `'信用'` as in `'中信证券信用账户'` / `'平安车险卡'` /
/// `'华侨城联名卡'` / `'民生超市购物卡'` do NOT qualify as explicit bank-issuer
/// context).
const List<String> _explicitBankIssuerContextWords = <String>[
  '银行',
  '储蓄',
  '借记',
  '信用卡',
  '贷记',
  '存折',
  '联名信用卡',
];

final RegExp _explicitMajorBankShortPattern = RegExp(
  r'(?:工行|农行|中行|建行|交行|邮储|招行|浦发|广发)(?![程政业李走动为车驶])',
);

/// Non-bank regulators, industry associations, and unbundled mainland policy /
/// private banks that share substrings with bundled banks and must never
/// false-match another institution's emblem.
const List<String> _nonAutoMatchInstitutions = <String>[
  '证监会',
  '银行业协会',
  '中国人民银行',
  '人民银行',
  '央行',
  '农业发展银行',
  '农发行',
  '微众',
  '网商',
  '新网银行',
  '苏宁银行',
  '苏商银行',
  '中信百信',
  '百信银行',
  '百信',
  '富民银行',
  '华瑞银行',
  '民商银行',
  '金城银行',
  '中关村银行',
  '振兴银行',
  '蓝海银行',
  '锡商银行',
  '新安银行',
  '华通银行',
  '亿联银行',
  '客商银行',
  '裕民银行',
  '村镇银行',
  '瑞银信',
];

final RegExp _ccbLongCardPrefix = RegExp(
  r'(?<![恐沙乌尼九白青黑玉神飞金银红火水天巨游盘卧成卡乘变石鱼猪蛟真祥瑞威猛铜铁木土风雷云雪冰炎魔圣皇帝王小大老双三四五六七八十百千万亿])龙卡',
);
final RegExp _abcJinsuiPrefix = RegExp(r'(?<![麦稻谷])金穗');
final RegExp _icbcMudanCardPattern = RegExp(r'牡丹(?![江园花区路街亭])');

final List<(String, RegExp, bool)>
_reviewedBankAsciiPatterns = <(String, RegExp, bool)>[
  for (final (ref, code, requireUpperOrBankContext)
      in const <(String, String, bool)>[
        ('builtin:bank-icon.sc', 'Standard Chartered', false),
        ('builtin:bank-icon.bankofamerica', 'Bank of America', false),
        ('builtin:bank-icon.chinadb', 'Deutsche Bank', false),
        ('builtin:bank-icon.jpmorganchina', 'JP Morgan', false),
        ('builtin:bank-icon.abnamro', 'ABN AMRO', false),
        ('builtin:bank.czbank', 'CZBANK', false),
        ('builtin:bank.hengfeng', 'HFBANK', false),
        ('builtin:bank.hengfeng', 'EGBANK', false),
        ('builtin:bank.zabank', 'ZABank', false),
        ('builtin:bank.zabank', 'ZA Bank', false),
        ('builtin:bank.bocom', 'BANKCOMM', false),
        ('builtin:bank.bocom', 'BOCOM', false),
        ('builtin:bank.citic', 'CITIC', false),
        ('builtin:bank.citic', 'CNCB', false),
        ('builtin:bank.boc', 'BOCHK', false),
        ('builtin:bank.icbc', 'ICBC', false),
        ('builtin:bank.cmbc', 'CMBC', false),
        ('builtin:bank.psbc', 'PSBC', false),
        ('builtin:bank.spdb', 'SPDB', false),
        ('builtin:bank.bohai', 'CBHB', false),
        ('builtin:bank.boc', 'BOC', false),
        ('builtin:bank.ccb', 'CCB', false),
        ('builtin:bank.cmb', 'CMB', false),
        ('builtin:bank.cgb', 'CGB', false),
        ('builtin:bank.cgb', 'GDB', false),
        ('builtin:bank.ceb', 'CEB', false),
        ('builtin:bank.pingan', 'PAB', false),
        ('builtin:bank.hxb', 'HXB', false),
        ('builtin:bank.cib', 'CIB', false),
        ('builtin:bank.abc', 'ABC', true),
        ('builtin:bank-icon.bankofbeijing', 'BANKOFBEIJING', false),
        ('builtin:bank-icon.bankoftianjin', 'BANKOFTIANJIN', false),
        ('builtin:bank-icon.bankoftianjin', 'TCCB', false),
        ('builtin:bank-icon.bankofamerica', 'BANKOFAMERICA', false),
        ('builtin:bank-icon.jpmorganchina', 'JPMORGANCHINA', false),
        ('builtin:bank-icon.jpmorganchina', 'JPMORGAN', false),
        ('builtin:bank-icon.societegenerale', 'SOCIETEGENERALE', false),
        ('builtin:bank-icon.rbcroyalbank', 'RBCROYALBANK', false),
        ('builtin:bank-icon.scotiabank', 'SCOTIABANK', false),
        ('builtin:bank-icon.citibank', 'CITIBANK', false),
        ('builtin:bank-icon.citibank', 'CITI', false),
        ('builtin:bank-icon.hangseng', 'HANGSENG', false),
        ('builtin:bank-icon.barclays', 'BARCLAYS', false),
        ('builtin:bank-icon.uobchina', 'UOBCHINA', false),
        ('builtin:bank-icon.fubonchina', 'FUBONCHINA', false),
        ('builtin:bank-icon.fubonchina', 'FUBON', false),
        ('builtin:bank-icon.cathaybk', 'CATHAYBK', false),
        ('builtin:bank-icon.sinopac', 'SINOPAC', false),
        ('builtin:bank-icon.abnamro', 'ABNAMRO', false),
        ('builtin:bank-icon.maybank', 'MAYBANK', false),
        ('builtin:bank-icon.hanabank', 'HANABANK', false),
        ('builtin:bank-icon.eximbank', 'EXIMBANK', false),
        ('builtin:bank-icon.jsbchina', 'JSBCHINA', false),
        ('builtin:bank-icon.csrcbank', 'CSRCBANK', false),
        ('builtin:bank-icon.suzhoubank', 'SUZHOUBANK', false),
        ('builtin:bank-icon.xmbankonline', 'XMBANKONLINE', false),
        ('builtin:bank-icon.shengjingbank', 'SHENGJINGBANK', false),
        ('builtin:bank-icon.dongguanbank', 'DONGGUANBANK', false),
        ('builtin:bank-icon.qlbchina', 'QLBCHINA', false),
        ('builtin:bank-icon.ncbchina', 'NCBCHINA', false),
        ('builtin:bank-icon.cqcbank', 'CQCBANK', false),
        ('builtin:bank-icon.trcbank', 'TRCBANK', false),
        ('builtin:bank-icon.drcbank', 'DRCBANK', false),
        ('builtin:bank-icon.sdebank', 'SDEBANK', false),
        ('builtin:bank-icon.grcbank', 'GRCBANK', false),
        ('builtin:bank-icon.whrcbank', 'WHRCBANK', false),
        ('builtin:bank-icon.xacbank', 'XACBANK', false),
        ('builtin:bank-icon.hzbank', 'HZBANK', false),
        ('builtin:bank-icon.hsbank', 'HSBANK', false),
        ('builtin:bank-icon.zybank', 'ZYBANK', false),
        ('builtin:bank-icon.zzbank', 'ZZBANK', false),
        ('builtin:bank-icon.z-bank', 'Z-BANK', false),
        ('builtin:bank-icon.o-bank', 'O-BANK', false),
        ('builtin:bank-icon.jx-bank', 'JX-BANK', false),
        ('builtin:bank-icon.jn-bank', 'JN-BANK', false),
        ('builtin:bank-icon.jnbank', 'JNBANK', false),
        ('builtin:bank-icon.hkbea', 'HKBEA', false),
        ('builtin:bank-icon.bjrcb', 'BJRCB', false),
        ('builtin:bank-icon.cqrcb', 'CQRCB', false),
        ('builtin:bank-icon.tjbhb', 'TJBHB', false),
        ('builtin:bank-icon.qdccb', 'QDCCB', false),
        ('builtin:bank-icon.cmbcn', 'CMBCN', false),
        ('builtin:bank-icon.hsbc', 'HSBC', false),
        ('builtin:bank-icon.ocbc', 'OCBC', false),
        ('builtin:bank-icon.mufg', 'MUFG', false),
        ('builtin:bank-icon.bosc', 'BOSC', false),
        ('builtin:bank-icon.srcb', 'SRCB', false),
        ('builtin:bank-icon.nbcb', 'NBCB', false),
        ('builtin:bank-icon.njcb', 'NJCB', false),
        ('builtin:bank-icon.gzcb', 'GZCB', false),
        ('builtin:bank-icon.bocd', 'BOCD', false),
        ('builtin:bank-icon.cscb', 'CSCB', false),
        ('builtin:bank-icon.hrbb', 'HRBB', false),
        ('builtin:bank-icon.wrcb', 'WRCB', false),
        ('builtin:bank-icon.czcb', 'CZCB', false),
        ('builtin:bank-icon.wzcb', 'WZCB', false),
        ('builtin:bank-icon.cdb', 'CDB', false),
        ('builtin:bank-icon.xib', 'XIB', false),
        ('builtin:bank-icon.dbs', 'DBS', false),
        ('builtin:bank-icon.uobchina', 'UOB', false),
        ('builtin:bank-icon.ubs', 'UBS', false),
        ('builtin:bank-icon.anz', 'ANZ', false),
        ('builtin:bank-icon.bmo', 'BMO', false),
        ('builtin:bank-icon.rbcroyalbank', 'RBC', false),
        ('builtin:bank-icon.qdccb', 'BQD', false),
        ('builtin:bank-icon.hkbea', 'BEA', true),
        ('builtin:bank-icon.bankofamerica', 'BOA', true),
        ('builtin:bank-icon.bcm', 'BCM', true),
        ('builtin:bank-icon.ibk', 'IBK', false),
      ])
    (
      ref,
      RegExp(
        '(?<![A-Za-z0-9])${code.split(' ').map(RegExp.escape).join(r'\s+')}(?![A-Za-z0-9])',
        caseSensitive: false,
      ),
      requireUpperOrBankContext,
    ),
];

final RegExp _upperAbcPattern = RegExp(r'(?<![A-Za-z0-9])ABC(?![A-Za-z0-9])');
final RegExp _upperBeaPattern = RegExp(r'(?<![A-Za-z0-9])BEA(?![A-Za-z0-9])');
final RegExp _upperBoaPattern = RegExp(
  r'(?<![A-Za-z0-9])(?:BOA|BoA)(?![A-Za-z0-9])',
);
final RegExp _upperBcmPattern = RegExp(r'(?<![A-Za-z0-9])BCM(?![A-Za-z0-9])');
final RegExp _jdECardPattern = RegExp(r'京东\s*e\s*卡', caseSensitive: false);
final RegExp _huabeiAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])huabei(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _baitiaoAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])baitiao(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _yuebaoAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])yuebao(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _wechatAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])(wechat|wxpay|tenpay)(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _alipayAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])alipay(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _ecnyAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])e-?cny(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _yunshanfuAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])yunshanfu(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _unionpayAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])union\s*pay(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _paypalAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])pay\s*pal(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _jdAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])jd(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _meituanAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])meituan(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _visaAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])visa(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _visaWeishiPattern = RegExp(r'威士(?!忌)');
final RegExp _mastercardAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])(master\s*card|maestro)(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _douyinAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])(douyin|tiktok)(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _xhsAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])xiaohongshu(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _githubAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])github(?![A-Za-z0-9])',
  caseSensitive: false,
);
final RegExp _telegramAsciiPattern = RegExp(
  r'(?<![A-Za-z0-9])telegram(?![A-Za-z0-9])',
  caseSensitive: false,
);

const List<String> _traditionalToSimplifiedPairs = <String>[
  '銀银',
  '儲储',
  '貸贷',
  '記记',
  '賬账',
  '帳账',
  '戶户',
  '農农',
  '郵邮',
  '發发',
  '設设',
  '業业',
  '聯联',
  '網网',
  '萬万',
  '達达',
  '順顺',
  '薩萨',
  '維维',
  '閃闪',
  '雲云',
  '幣币',
  '數数',
  '錢钱',
  '財财',
  '寶宝',
  '餘余',
  '額额',
  '唄呗',
  '條条',
  '團团',
  '東东',
  '亞亚',
  '國国',
  '華华',
  '滙汇',
  '匯汇',
  '豐丰',
  '恆恒',
  '眾众',
  '衆众',
  '門门',
  '僑侨',
  '灣湾',
  '臺台',
  '庫库',
  '廣广',
  '興兴',
  '長长',
  '開开',
  '進进',
  '關关',
  '際际',
  '資资',
  '證证',
  '險险',
  '壽寿',
  '產产',
  '醫医',
  '療疗',
  '購购',
  '禮礼',
  '園园',
  '學学',
  '員员',
  '車车',
  '鐵铁',
  '電电',
  '專专',
  '備备',
  '個个',
  '現现',
  '兌兑',
  '換换',
  '歐欧',
  '圓圆',
  '紅红',
  '書书',
  '報报',
  '墊垫',
  '銷销',
  '費费',
  '點点',
  '優优',
  '歡欢',
  '樂乐',
  '繽缤',
  '紛纷',
  '動动',
  '間间',
  '買买',
  '單单',
  '龍龙',
  '靈灵',
  '綠绿',
  '藍蓝',
  '黃黄',
  '雙双',
  '節节',
  '滬沪',
  '濱滨',
  '慶庆',
  '峽峡',
  '蘇苏',
  '錫锡',
  '寧宁',
  '揚扬',
  '鎮镇',
  '鹽盐',
  '連连',
  '遷迁',
  '陰阴',
  '崑昆',
  '義义',
  '烏乌',
  '溫温',
  '紹绍',
  '橋桥',
  '粵粤',
  '禪禅',
  '遠远',
  '頭头',
  '潤润',
  '魯鲁',
  '島岛',
  '齊齐',
  '濰潍',
  '煙烟',
  '臨临',
  '濟济',
  '萊莱',
  '營营',
  '棗枣',
  '莊庄',
  '廈厦',
  '閩闽',
  '蕪芜',
  '馬马',
  '贛赣',
  '饒饶',
  '漢汉',
  '鄭郑',
  '陽阳',
  '鄲郸',
  '滄沧',
  '張张',
  '晉晋',
  '爾尔',
  '瀋沈',
  '錦锦',
  '撫抚',
  '盤盘',
  '蘆芦',
  '嶺岭',
  '瀘泸',
  '綿绵',
  '貢贡',
  '貴贵',
  '蘭兰',
  '肅肃',
  '崙仑',
  '韓韩',
  '來来',
  '橫横',
  '協协',
  '會会',
  '監监',
  '誠诚',
  '諾诺',
  '羅罗',
  '吳吴',
  '瑪玛',
  '體体',
  '實实',
  '內内',
  '兒儿',
  '親亲',
  '職职',
  '務务',
  '機机',
  '場场',
  '區区',
  '廳厅',
  '飯饭',
  '館馆',
  '飲饮',
  '飾饰',
  '鐲镯',
  '鍊链',
  '鏈链',
  '錠锭',
  '獎奖',
  '債债',
  '還还',
  '線线',
  '綫线',
  '碼码',
  '處处',
  '辦办',
  '過过',
  '運运',
  '遊游',
  '藥药',
  '製制',
  '據据',
  '級级',
  '遞递',
  '補补',
  '貼贴',
  '嚴严',
  '為为',
  '爲为',
  '舉举',
  '億亿',
  '側侧',
  '黨党',
  '養养',
  '軍军',
  '淨净',
  '減减',
  '凱凯',
  '創创',
  '劵券',
  '臥卧',
  '變变',
  '號号',
  '後后',
  '鹹咸',
  '聖圣',
  '壯壮',
  '復复',
  '複复',
  '審审',
  '對对',
  '應应',
  '歸归',
  '徵征',
  '徑径',
  '懷怀',
  '憤愤',
  '擴扩',
  '摺折',
  '無无',
  '時时',
  '術术',
  '殺杀',
  '雜杂',
  '楊杨',
  '極极',
  '檔档',
  '樑梁',
  '樓楼',
  '氣气',
  '瀝沥',
  '漁渔',
  '滿满',
  '燈灯',
  '豬猪',
  '積积',
  '穩稳',
  '紙纸',
  '終终',
  '統统',
  '綏绥',
  '榮荣',
  '蟻蚁',
  '螞蚂',
  '觀观',
  '計计',
  '話话',
  '穀谷',
  '貝贝',
  '負负',
  '貨货',
  '贊赞',
  '讚赞',
  '軌轨',
  '輛辆',
  '邊边',
  '遼辽',
  '邁迈',
  '違违',
  '鄒邹',
  '裡里',
  '裏里',
  '鈔钞',
  '銅铜',
  '閘闸',
  '閬阆',
  '隊队',
  '隴陇',
  '陝陕',
  '靜静',
  '麵面',
  '麪面',
  '頂顶',
  '風风',
  '飛飞',
  '駛驶',
  '駕驾',
  '魚鱼',
  '鮮鲜',
  '麥麦',
  '與与',
  '習习',
  '從从',
  '獸兽',
  '冊册',
  '擊击',
  '別别',
  '劇剧',
  '勞劳',
  '賣卖',
  '圖图',
  '妝妆',
  '粧妆',
  '娛娱',
  '嬰婴',
  '寵宠',
  '寬宽',
  '賓宾',
  '屬属',
  '帶带',
  '當当',
  '戀恋',
  '願愿',
  '戲戏',
  '護护',
  '擇择',
  '掛挂',
  '攝摄',
  '構构',
  '標标',
  '樁桩',
  '檢检',
  '潔洁',
  '燒烧',
  '愛爱',
  '貓猫',
  '確确',
  '稅税',
  '籃篮',
  '類类',
  '糧粮',
  '約约',
  '紀纪',
  '給给',
  '絡络',
  '績绩',
  '續续',
  '膚肤',
  '膠胶',
  '腦脑',
  '藝艺',
  '裝装',
  '見见',
  '視视',
  '覽览',
  '訂订',
  '訓训',
  '訊讯',
  '識识',
  '診诊',
  '試试',
  '請请',
  '讀读',
  '課课',
  '調调',
  '敗败',
  '轉转',
  '軟软',
  '輩辈',
  '輸输',
  '選选',
  '鍋锅',
  '鏡镜',
  '閒闲',
  '閑闲',
  '閱阅',
  '隨随',
  '預预',
  '頻频',
  '騎骑',
  '証证',
  '戸户',
  '舘馆',
  '菸烟',
  '髮发',
];

final Map<int, int> _traditionalToSimplifiedCodeUnits = <int, int>{
  for (final pair in _traditionalToSimplifiedPairs)
    pair.codeUnitAt(0): pair.codeUnitAt(1),
};

/// Folds full-width ASCII printable characters (`！`..`～`), ideographic space
/// (`　`), and HK/Macau/TW Traditional Chinese financial characters (`中銀香港`,
/// `滙豐`/`匯豐`, `恆生銀行`, `眾安銀行`, `東亞銀行`, `國泰世華`, `永豐銀行`,
/// `澳門商業銀行`, `萬事達`, `銀聯`) to canonical half-width Simplified form.
String normalizeInstitutionMatchInput(String raw) {
  var needsFold = false;
  for (var i = 0; i < raw.length; i++) {
    final cu = raw.codeUnitAt(i);
    if (cu == 0x3000 ||
        (cu >= 0xFF01 && cu <= 0xFF5E) ||
        _traditionalToSimplifiedCodeUnits.containsKey(cu)) {
      needsFold = true;
      break;
    }
  }
  if (!needsFold) return raw.trim();
  final buf = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final cu = raw.codeUnitAt(i);
    if (cu == 0x3000) {
      buf.writeCharCode(0x20);
    } else if (cu >= 0xFF01 && cu <= 0xFF5E) {
      buf.writeCharCode(cu - 0xFEE0);
    } else {
      buf.writeCharCode(_traditionalToSimplifiedCodeUnits[cu] ?? cu);
    }
  }
  return buf.toString().trim();
}

final RegExp _nonBankHangFollowPattern = RegExp(r'^[程政业李走动为车驶]');
final RegExp _kouHangPrefixedByCjkPattern = RegExp(
  r'(?<=[\u4e00-\u9fff])(?<!的)口行',
);
final RegExp _kouHangAccountContextPattern = RegExp(r'[卡户账储借信贷折存资薪款银]');

const List<String> _unbundledRuralBankMarkers = <String>[
  '农商',
  '农村商业',
  '农村信用',
  '农信',
  '农村合作',
  '农合',
  '信用社',
];

final Map<String, RegExp> _nonBankBareKeywordFollowPatterns = <String, RegExp>{
  '招商': RegExp(r'^(?:局|蛇口|轮船|公路|积余|南油|港口|花园城|地产|物业|大厦)'),
  '中信': RegExp(r'^(?:书店|出版|重工|特钢|金属|海直|国安|泰富|大厦)'),
  '兴业': RegExp(r'^(?:太古汇|矿业|银锡|科技|大厦|路)'),
  '民生': RegExp(r'^(?:超市|药业|医药|电商|轮船|教育|一卡通|路)'),
  '华夏': RegExp(r'^(?:航空|幸福|影城|视听|眼科)'),
  '众安': RegExp(r'^(?:在线|科技|健康|国际)'),
  '渤海': RegExp(r'^(?:轮渡|租赁|汽车|化学|活塞)'),
  '花旗': RegExp(r'^参'),
};

bool _containsAny(String text, List<String> needles) {
  for (final n in needles) {
    if (text.contains(n)) return true;
  }
  return false;
}

bool _containsBankCjkKeyword(String text, String kw) {
  final bareFollowGuard = _nonBankBareKeywordFollowPatterns[kw];
  var start = 0;
  while (true) {
    final idx = text.indexOf(kw, start);
    if (idx < 0) return false;
    final after = idx + kw.length;
    if (kw.length == 2 && kw.endsWith('行')) {
      if (after < text.length &&
          _nonBankHangFollowPattern.hasMatch(text.substring(after))) {
        start = idx + 1;
        continue;
      }
    }
    if (kw == '民生' && idx >= 2 && text.substring(idx - 2, idx) == '国联') {
      start = idx + 1;
      continue;
    }
    if (bareFollowGuard != null &&
        after < text.length &&
        bareFollowGuard.hasMatch(text.substring(after))) {
      start = idx + 1;
      continue;
    }
    return true;
  }
}

InstitutionAutoMatch _bankMatchFor(String ref) {
  final desc = BankIconCatalog.bundled.descriptorFor(ref)!;
  return InstitutionAutoMatch(
    iconKey: desc.reference,
    colorHex: desc.defaultColorHex,
    displayName: desc.displayName,
    svgAssetPath: desc.assetPath,
  );
}

InstitutionAutoMatch _extraMatchFor(ExtraVectorIconSpec spec) =>
    InstitutionAutoMatch(
      iconKey: spec.canonicalKey,
      colorHex: spec.defaultColorHex,
      displayName: spec.displayName,
      svgAssetPath: spec.assetPath,
    );

/// Smartly matches [rawName] against all 210 calibrated commercial/policy/
/// regional/international banks in [BankIconCatalog.bundled] and curated
/// payment/card-network/social platforms, strictly rejecting non-bank
/// regulators/associations (`pbc`, `china-cba`, `csrc`), unbundled mainland
/// policy/private banks (`农业发展银行`, `微众银行`, `网商银行`, `苏宁银行`), and
/// ambiguous non-bank names (`交通卡`, `北京交通一卡通`, `平安人寿`, `众安财险`,
/// `华夏基金`, `中信建投`, `员工银行卡`, `网上银行`, `抖音月付`, `美团月付`, `京东e卡`,
/// `朝朝宝`, `abcde`) on both asset accounts and `BankCard` memos.
InstitutionAutoMatch? matchReviewedInstitution(
  String rawName, {
  int? assetType,
  bool isBankCardMemo = false,
}) {
  final name = normalizeInstitutionMatchInput(rawName);
  if (name.isEmpty) return null;
  if (!isBankCardMemo && assetType == AssetType.debt) return null;

  if (_containsAny(name, _nonAutoMatchInstitutions)) {
    return null;
  }

  final lower = name.toLowerCase();
  final nameWithoutYikatong = name.replaceAll('一卡通', '');
  final hasExplicitCardOrBankWord = _containsAny(
    nameWithoutYikatong,
    _bankingContextWords,
  );
  final hasBankContext = isBankCardMemo || hasExplicitCardOrBankWord;
  final hasStrictBankContext = _containsAny(name, _strictBankingContextWords);
  final hasExplicitBankIssuer = _containsAny(
    name,
    _explicitBankIssuerContextWords,
  );
  final hasExplicitBankOrMajorShort =
      hasExplicitBankIssuer || _explicitMajorBankShortPattern.hasMatch(name);

  // Non-SVG credit/gift/wealth sub-brands keep their dedicated Material presets
  // (`virtual_credit`, `credit_line`, `gift_card`, `wealth`) and never
  // false-match a bank emblem on `BankCard` memos either.
  if (name.contains('先享后付') ||
      name.contains('信用购') ||
      name.contains('借呗') ||
      name.contains('微粒贷') ||
      name.contains('金条') ||
      name.contains('分付') ||
      name.contains('消费金融') ||
      name.contains('好期贷') ||
      name.contains('放心借') ||
      name.contains('借条') ||
      name.contains('借钱') ||
      name.contains('借去花') ||
      name.contains('拿去花') ||
      name.contains('任性付') ||
      name.contains('任性贷') ||
      name.contains('有钱花') ||
      name.contains('安逸花') ||
      name.contains('滴水贷') ||
      name.contains('度小满') ||
      name.contains('招联') ||
      name.contains('平安普惠') ||
      name.contains('美团月付') ||
      (name.contains('美团') && name.contains('月付')) ||
      name.contains('抖音月付') ||
      (name.contains('抖音') && name.contains('月付')) ||
      _jdECardPattern.hasMatch(name) ||
      name.contains('朝朝宝') ||
      name.contains('朝朝盈') ||
      name.contains('余利宝') ||
      name.contains('理财通')) {
    return null;
  }

  // Insurance policies, insurance cards & JV insurers (e.g. 平安保险 / 平安车险卡 /
  // 众安保险卡 / 招商信诺 / 招商仁和 / 交银康联 / 中信保诚 / 光大永明 / 工银安盛) stay
  // insurance unless an explicit bank/debit/credit-card context (`银行`, `储蓄`,
  // `信用卡`, etc.) exists.
  if (!hasExplicitBankIssuer &&
      _containsAny(name, const <String>[
        '保险',
        '保单',
        '车险',
        '寿险',
        '重疾险',
        '医疗险',
        '意外险',
        '健康险',
        '养老险',
        '人寿',
        '财险',
        '产险',
        '年金',
        '招商信诺',
        '招商仁和',
        '交银康联',
        '中信保诚',
        '光大永明',
        '工银安盛',
        '中银三星',
        '中德安联',
      ])) {
    return null;
  }

  // Brokerage / margin (`信用账户`) / shareholder (`股东卡`) / fund / futures /
  // trust accounts & fund/securities JVs (`中信建投`, `中信里昂`, `汇丰晋信`,
  // `中银国际`, `招银国际`, `交银国际`, `国投瑞银`, `工银瑞信`, `交银施罗德`, `农银汇理`,
  // `浦银安盛`, `民生加银`, `光大保德信`) stay stock/fund/wealth unless an
  // explicit bank/debit/credit-card context exists.
  if (!hasExplicitBankIssuer &&
      (_containsAny(name, const <String>[
            '证券',
            '券商',
            '基金',
            '股票',
            '股东卡',
            '定投',
            '期货',
            '信托',
            '中信建投',
            '中信里昂',
            '中银国际',
            '招银国际',
            '交银国际',
            '建银国际',
            '工银国际',
            '农银国际',
            '浦银国际',
            '民银国际',
            '汇丰晋信',
            '汇丰前海',
            '兴业全球',
            '兴证全球',
            '恒生前海',
            '东亚前海',
            '国联民生',
            '国投瑞银',
            '美银美林',
            '工银瑞信',
            '交银施罗德',
            '农银汇理',
            '浦银安盛',
            '民生加银',
            '光大保德信',
            'A股',
            '港股',
            '美股',
          ]) ||
          lower.contains('etf'))) {
    return null;
  }

  // Non-bank medical, campus, dining, supermarket, access, and retail
  // membership/gift cards (e.g. `平安医保卡`, `众安健康卡`, `众安健康户`,
  // `上海交通大学校园卡`, `浙江工商大学一卡通`, `大华超市卡`, `民生超市购物卡`,
  // `兴业太古汇会员卡`, `招商局食堂卡`, `交通门禁卡`) stay on their dedicated preset
  // icons unless an explicit bank issuer (`银行`, `信用卡`, `储蓄`, `工行`, `招行`,
  // etc.) is named.
  if (!hasExplicitBankOrMajorShort &&
      _containsAny(name, const <String>[
        '医保',
        '健康卡',
        '健康户',
        '购物卡',
        '礼品卡',
        '超市卡',
        '星礼卡',
        '商通卡',
        '会员卡',
        '会员',
        '储值卡',
        '储值',
        '充值',
        '加油卡',
        '饭卡',
        '食堂',
        '校园卡',
        '学生卡',
        '大学',
        '学院',
        '中学',
        '小学',
        '学校',
        '餐卡',
        '公交卡',
        '地铁卡',
        '门禁',
        '停车卡',
        '物业卡',
        '燃气卡',
        '水卡',
        '电卡',
        '洗车卡',
        '健身卡',
        '借书卡',
        '读书卡',
      ])) {
    return null;
  }

  // Digital RMB (e-CNY) wallets often include the operating bank name
  // (e.g. "工行数字人民币", "建行数币钱包") and should display the e-CNY emblem
  // on asset accounts (and not misattribute to a bank card on BankCard memos).
  if (name.contains('数字人民币') ||
      name.contains('数币') ||
      _ecnyAsciiPattern.hasMatch(name)) {
    return isBankCardMemo
        ? null
        : _extraMatchFor(_extraVectorByKey['builtin:pay.ecny']!);
  }

  // 1. Check unambiguous bank CJK names, colloquial short names & app brands
  //    (issuing bank always beats card networks such as Visa/Mastercard/银联).
  for (final (ref, keywords) in _reviewedBankCjkKeywords) {
    for (final kw in keywords) {
      if (_containsBankCjkKeyword(name, kw)) {
        return _bankMatchFor(ref);
      }
    }
  }

  // 2. Check boundary-guarded `*银` & `*行` institutional prefixes (e.g.
  //    "工银储蓄卡", "个人招银信用卡", "工资上银卡", "家庭中银储蓄卡", "香港瑞银储蓄户",
  //    "美国美银储蓄卡", "口行", "工资甬行卡", "个人厦行卡", "备用徽行卡").
  for (final (ref, _, pattern) in _guardedBankYinPatterns) {
    if (pattern.hasMatch(name)) {
      return _bankMatchFor(ref);
    }
  }
  for (final (ref, stem, pattern) in _guardedBankHangPatterns) {
    if (pattern.hasMatch(name)) {
      if (stem == '口行' &&
          _kouHangPrefixedByCjkPattern.hasMatch(name) &&
          !_kouHangAccountContextPattern.hasMatch(name)) {
        continue;
      }
      return _bankMatchFor(ref);
    }
  }

  // 3. Check contextual CJK stems & card-series prefixes (e.g. "工商工资卡",
  //    "建设储蓄卡", "龙卡信用卡", "金穗借记卡", "牡丹灵通卡", "平安储蓄卡",
  //    "交通信用卡", "恒生储蓄卡", "徽商储蓄卡", "富邦信用卡", "永丰储蓄卡").
  if (hasBankContext) {
    final isTransitCardContext =
        _containsAny(name, _transitCardContextWords) && !hasStrictBankContext;
    final isNonStrictYikatong = name.contains('一卡通') && !hasStrictBankContext;
    final isUnbundledRuralBank = _containsAny(name, _unbundledRuralBankMarkers);
    if (!isUnbundledRuralBank && !isNonStrictYikatong) {
      for (final (ref, stem) in _contextualBankCjkStems) {
        if (ref == 'builtin:bank.bocom' && isTransitCardContext) {
          continue;
        }
        if (ref == 'builtin:bank.psbc' && name.contains('快递')) {
          continue;
        }
        if (_strictContextStemRefs.contains(ref) && !hasStrictBankContext) {
          continue;
        }
        final guardedPattern = _guardedContextualStemPatterns[ref];
        if (guardedPattern != null) {
          if (guardedPattern.hasMatch(name)) {
            return _bankMatchFor(ref);
          }
          continue;
        }
        if (name.contains(stem)) {
          return _bankMatchFor(ref);
        }
      }
    }
    if (_ccbLongCardPrefix.hasMatch(name)) {
      return _bankMatchFor('builtin:bank.ccb');
    }
    if (_abcJinsuiPrefix.hasMatch(name)) {
      return _bankMatchFor('builtin:bank.abc');
    }
    if (hasExplicitCardOrBankWord && _icbcMudanCardPattern.hasMatch(name)) {
      return _bankMatchFor('builtin:bank.icbc');
    }
  }

  // 4. Check ASCII bank codes with strict alphanumeric word boundaries.
  for (final (ref, pattern, requireUpperOrBankContext)
      in _reviewedBankAsciiPatterns) {
    if (pattern.hasMatch(name)) {
      if (requireUpperOrBankContext) {
        final isAllowed = switch (ref) {
          'builtin:bank.abc' =>
            hasBankContext || _upperAbcPattern.hasMatch(name),
          'builtin:bank-icon.hkbea' =>
            hasStrictBankContext || _upperBeaPattern.hasMatch(name),
          'builtin:bank-icon.bankofamerica' =>
            hasStrictBankContext || _upperBoaPattern.hasMatch(name),
          'builtin:bank-icon.bcm' =>
            hasStrictBankContext || _upperBcmPattern.hasMatch(name),
          _ => hasBankContext,
        };
        if (!isAllowed) continue;
      }
      return _bankMatchFor(ref);
    }
  }

  // 5. Payment tools, card networks & social wallets.
  //    Asset accounts match wallets, card networks, and social platforms;
  //    bank-card memos also match pure card networks (银联 / Visa / Mastercard)
  //    when no specific issuing bank was named.
  if (!isBankCardMemo) {
    if (name.contains('花呗') || _huabeiAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['huabei']!);
    }
    if (name.contains('白条') || _baitiaoAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['baitiao']!);
    }
    if (name.contains('余额宝') || _yuebaoAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:pay.yuebao']!);
    }
    if (name.contains('微信') ||
        name.contains('零钱通') ||
        name.contains('财付通') ||
        _wechatAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['wechat_pay']!);
    }
    if (name.contains('支付宝') ||
        name.contains('小荷包') ||
        _alipayAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['alipay']!);
    }
    if (name.contains('云闪付') || _yunshanfuAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:pay.yunshanfu']!);
    }
    if (name.contains('银联') || _unionpayAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['unionpay']!);
    }
    if (name.contains('贝宝') || _paypalAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['paypal_intl']!);
    }
    if (name.contains('京东') || _jdAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:pay.jd']!);
    }
    if (name.contains('美团') || _meituanAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:pay.meituan']!);
    }
    if (name.contains('维萨') ||
        _visaWeishiPattern.hasMatch(name) ||
        _visaAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:pay.visa']!);
    }
    if (name.contains('万事达') ||
        name.contains('万事顺') ||
        name.contains('万事网联') ||
        _mastercardAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:pay.mastercard']!);
    }
    if (name.contains('抖音') || _douyinAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:social.douyin']!);
    }
    if (name.contains('小红书') || _xhsAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:social.xiaohongshu']!);
    }
    if (_githubAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:social.github']!);
    }
    if (name.contains('电报钱包') || _telegramAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:social.telegram']!);
    }
  } else {
    if (name.contains('银联') || _unionpayAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['unionpay']!);
    }
    if (name.contains('维萨') ||
        _visaWeishiPattern.hasMatch(name) ||
        _visaAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:pay.visa']!);
    }
    if (name.contains('万事达') ||
        name.contains('万事顺') ||
        name.contains('万事网联') ||
        _mastercardAsciiPattern.hasMatch(name)) {
      return _extraMatchFor(_extraVectorByKey['builtin:pay.mastercard']!);
    }
  }

  return null;
}
