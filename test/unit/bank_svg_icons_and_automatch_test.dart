import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/app/providers.dart';
import 'package:tallyisle/data/csv_import/csv_excel_service.dart';
import 'package:tallyisle/data/db/database.dart';
import 'package:tallyisle/data/db/seed.dart' show defaultBookId;
import 'package:tallyisle/domain/model/codes.dart';
import 'package:tallyisle/domain/rules/bank_icon_catalog.dart';
import 'package:tallyisle/domain/rules/csv_excel_codec.dart';
import 'package:tallyisle/domain/rules/csv_excel_rules.dart'
    show csvExportHeader15;
import 'package:tallyisle/domain/rules/template_card_rules.dart';
import 'package:tallyisle/features/assets/asset_editor_page.dart';
import 'package:tallyisle/features/assets/assets_page.dart';
import 'package:tallyisle/features/bank_cards/bank_cards_page.dart';
import 'package:tallyisle/features/common/catalog_icons.dart';
import 'package:tallyisle/features/common/svg_vector_icon.dart';
import 'package:tallyisle/main.dart' show registerBundledIconLicenses;

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 14; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _disposeApp(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await _settle(tester);
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final projectRoot = Directory.current;
  final iconsDir = Directory(p.join(projectRoot.path, 'assets', 'icons'));
  final banksDir = Directory(
    p.join(projectRoot.path, 'assets', 'icons', 'banks'),
  );

  String relativeAssetPath(File f) =>
      p.relative(f.path, from: projectRoot.path).replaceAll(r'\', '/');

  List<File> allSvgFiles(Directory dir) =>
      dir
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => p.extension(f.path).toLowerCase() == '.svg')
          .toList()
        ..sort((a, b) => relativeAssetPath(a).compareTo(relativeAssetPath(b)));

  group('BankIconCatalog & MIT license contract', () {
    test(
      'BankIconCatalog.bundled matches catalog.json 1:1 (19 reviewed + 194 library) and validates boundaries',
      () async {
        final catalogFile = File(
          p.join(projectRoot.path, 'assets', 'icons', 'banks', 'catalog.json'),
        );
        expect(catalogFile.existsSync(), isTrue);

        final fromJson = BankIconCatalog.fromJson(
          catalogFile.readAsStringSync(),
        );
        expect(fromJson.entries.length, 213);
        expect(fromJson.reviewedEntries.length, 19);
        expect(fromJson.libraryEntries.length, 194);
        expect(BankIconCatalog.bundled.entries, equals(fromJson.entries));

        final bankFiles = allSvgFiles(banksDir).map(relativeAssetPath).toSet();
        expect(
          fromJson.entries.map((e) => e.assetPath).toSet(),
          equals(bankFiles),
        );

        final verified = await loadVerifiedBankIconCatalog();
        expect(verified.entries.length, 213);
        expect(
          verified.pathFor('builtin:bank.cmb'),
          'assets/icons/banks/cmb.svg',
        );
        expect(
          verified.pathFor('builtin:bank.zabank'),
          'assets/icons/banks/zabank.svg',
        );
        expect(
          verified.pathFor('builtin:bank-icon.bosc'),
          'assets/icons/banks/library/bosc.svg',
        );

        // docs/modules/asset-overview.md R7: Verify corrected displayNames & search aliases for the 5 mislabeled banks:
        final sc = BankIconCatalog.bundled.descriptorFor(
          'builtin:bank-icon.sc',
        )!;
        expect(sc.displayName, '渣打银行');
        expect(sc.aliases, containsAll(<String>['渣打', 'Standard Chartered']));
        expect(sc.matchesSearch('渣打'), isTrue);
        expect(sc.matchesSearch('standard chartered'), isTrue);
        // Full-width IME ASCII queries fold cleanly in catalog search:
        expect(
          BankIconCatalog.bundled
              .descriptorFor('builtin:bank.icbc')!
              .matchesSearch('ＩＣＢＣ'),
          isTrue,
        );
        expect(
          extraVectorIconCatalog
              .firstWhere((e) => e.reference == 'builtin:pay.visa')
              .matchesSearch('ＶＩＳＡ'),
          isTrue,
        );

        expect(
          BankIconCatalog.bundled
              .descriptorFor('builtin:bank-icon.bankoftianjin')!
              .displayName,
          '天津银行',
        );
        expect(
          BankIconCatalog.bundled
              .descriptorFor('builtin:bank-icon.xmbankonline')!
              .displayName,
          '厦门银行',
        );
        expect(
          BankIconCatalog.bundled
              .descriptorFor('builtin:bank-icon.jn-bank')!
              .displayName,
          '济宁银行',
        );
        final jnbank = BankIconCatalog.bundled.descriptorFor(
          'builtin:bank-icon.jnbank',
        )!;
        expect(jnbank.displayName, '江南农商银行');
        expect(jnbank.defaultColorHex, '#9B2021');
        expect(jnbank.matchesSearch('江南农商'), isTrue);
        expect(jnbank.matchesSearch('江苏江南农村商业银行'), isTrue);
        // Traditional Chinese queries fold cleanly in catalog search:
        expect(
          BankIconCatalog.bundled
              .descriptorFor('builtin:bank-icon.hsbc')!
              .matchesSearch('滙豐'),
          isTrue,
        );
        expect(
          BankIconCatalog.bundled
              .descriptorFor('builtin:bank-icon.hsbc')!
              .matchesSearch('匯豐'),
          isTrue,
        );
        expect(
          BankIconCatalog.bundled
              .descriptorFor('builtin:bank-icon.hangseng')!
              .matchesSearch('恆生'),
          isTrue,
        );
        expect(
          extraVectorIconCatalog
              .firstWhere((e) => e.reference == 'builtin:pay.mastercard')
              .matchesSearch('萬事達'),
          isTrue,
        );
        expect(
          BankIconCatalog.bundled
              .descriptorFor('builtin:bank-icon.norincogroup')!
              .displayName,
          '兵器财务',
        );

        // Rejects malformed / path-traversal / wrong-namespace references:
        for (final invalid in const <String?>[
          null,
          '',
          'bank.icbc',
          'builtin:bank.',
          'builtin:bank-icon.',
          'builtin:bank.ICBC',
          'builtin:bank../secret',
          'builtin:bank.foo/bar',
          r'builtin:bank.foo\bar',
          'builtin:bank.foo.svg',
        ]) {
          expect(BankIconCatalog.isReference(invalid), isFalse);
          expect(BankIconCatalog.assetPathFor(invalid), isNull);
        }

        // Rejects reviewed icon in library namespace or source_label_only with entity code:
        expect(
          () => BankIconCatalog.fromJson(
            jsonEncode({
              'schemaVersion': 1,
              'icons': [
                {
                  'ref': 'builtin:bank-icon.boc',
                  'relatedEntityCode': 'bank.boc',
                  'displayName': '中国银行',
                  'aliases': const <String>[],
                  'assetPath': 'assets/icons/banks/library/boc.svg',
                  'reviewStatus': 'reviewed',
                },
              ],
            }),
          ),
          throwsFormatException,
        );
        expect(
          () => BankIconCatalog.fromJson(
            jsonEncode({
              'schemaVersion': 1,
              'icons': [
                {
                  'ref': 'builtin:bank-icon.boc',
                  'relatedEntityCode': 'bank.boc',
                  'displayName': '中国银行',
                  'aliases': const <String>[],
                  'assetPath': 'assets/icons/banks/library/boc.svg',
                  'reviewStatus': 'source_label_only',
                },
              ],
            }),
          ),
          throwsFormatException,
        );
      },
    );

    test(
      'bundled MIT license file exists and registers cleanly in Flutter LicenseRegistry',
      () async {
        final licenseFile = File(
          p.join(
            projectRoot.path,
            'assets',
            'icons',
            'banks',
            'LICENSE.icongo-bank-logos.txt',
          ),
        );
        expect(licenseFile.existsSync(), isTrue);
        expect(licenseFile.readAsStringSync(), contains('MIT License'));

        registerBundledIconLicenses();
        final entries = await LicenseRegistry.licenses.toList();
        expect(
          entries.any((e) => e.packages.contains('icongo/bank-logos')),
          isTrue,
        );
      },
    );
  });

  group('Zero-dependency SvgVectorDocument parser & Canvas renderer', () {
    test(
      'parses, security-validates, and paints all 241 bundled SVG files cleanly',
      () {
        final files = allSvgFiles(iconsDir);
        expect(files.length, 241);

        for (final file in files) {
          final rel = relativeAssetPath(file);
          final raw = file.readAsStringSync();
          final doc = SvgVectorDocument.parse(raw, sourceLabel: rel);
          expect(doc.viewBox.width, greaterThan(0), reason: rel);
          expect(doc.viewBox.height, greaterThan(0), reason: rel);
          expect(doc.ops, isNotEmpty, reason: rel);

          // Paint onto a real PictureRecorder canvas at 48x48 without throwing.
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder, const Rect.fromLTWH(0, 0, 48, 48));
          doc.paint(canvas, const Size(48, 48));
          final pic = recorder.endRecording();
          pic.dispose();
        }

        // Rejects unsafe active SVG constructs:
        expect(
          () => SvgVectorDocument.parse(
            '<svg viewBox="0 0 24 24"><script>alert(1)</script></svg>',
          ),
          throwsFormatException,
        );
        expect(
          () => SvgVectorDocument.parse(
            '<svg viewBox="0 0 24 24"><path d="M0 0L10 10" onclick="x()"/></svg>',
          ),
          throwsFormatException,
        );
        expect(
          () => SvgVectorDocument.parse(
            '<!DOCTYPE svg><svg viewBox="0 0 24 24"><path d="M0 0L10 10"/></svg>',
          ),
          throwsFormatException,
        );
      },
    );

    test(
      'rasterizes all 12 new bank & payment SVGs with non-empty pixels and verifies Mastercard/Visa geometry & colors',
      () async {
        const newSvgPaths = <String>[
          'assets/icons/banks/zabank.svg',
          'assets/icons/huabei.svg',
          'assets/icons/baitiao.svg',
          'assets/icons/paypal.svg',
          'assets/icons/unionpay.svg',
          'assets/icons/yuebao.svg',
          'assets/icons/ecny.svg',
          'assets/icons/yunshanfu.svg',
          'assets/icons/jd.svg',
          'assets/icons/meituan.svg',
          'assets/icons/visa.svg',
          'assets/icons/mastercard.svg',
        ];

        Future<ByteData> rasterize(String relPath, int side) async {
          final raw = File(
            p.join(projectRoot.path, relPath),
          ).readAsStringSync();
          expect(raw.toLowerCase(), isNot(contains('<?xml')), reason: relPath);
          expect(
            raw.toLowerCase(),
            isNot(contains('<!doctype')),
            reason: relPath,
          );
          expect(raw, isNot(contains('p-id=')), reason: relPath);
          expect(raw, isNot(contains('class="icon"')), reason: relPath);

          final doc = SvgVectorDocument.parse(raw, sourceLabel: relPath);
          final recorder = ui.PictureRecorder();
          final s = side.toDouble();
          final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, s, s));
          doc.paint(canvas, Size(s, s));
          final pic = recorder.endRecording();
          final img = await pic.toImage(side, side);
          try {
            final rgba = await img.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            );
            return rgba!;
          } finally {
            img.dispose();
            pic.dispose();
          }
        }

        for (final relPath in newSvgPaths) {
          final rgba = await rasterize(relPath, 96);
          var opaquePixels = 0;
          for (var offset = 0; offset < rgba.lengthInBytes; offset += 4) {
            if (rgba.getUint8(offset + 3) > 32) opaquePixels++;
          }
          expect(
            opaquePixels,
            greaterThan(200),
            reason: '$relPath rendered blank or near-empty ($opaquePixels px)',
          );
        }

        // Verify Mastercard 3-circle horizontal alignment at y=64 (midline of 128x128):
        // Left circle (~x=28, y=64) = #EB001B, Center overlap (x=64, y=64) = #FF5F00,
        // Right circle (~x=100, y=64) = #F79E1B.
        final mcRgba = await rasterize('assets/icons/mastercard.svg', 128);
        (int, int, int, int) pixelAt(ByteData data, int side, int x, int y) {
          final idx = (y * side + x) * 4;
          return (
            data.getUint8(idx),
            data.getUint8(idx + 1),
            data.getUint8(idx + 2),
            data.getUint8(idx + 3),
          );
        }

        final (lr, lg, lb, la) = pixelAt(mcRgba, 128, 28, 64);
        expect(la, 255);
        expect((lr - 0xEB).abs(), lessThanOrEqualTo(2));
        expect(lg, lessThanOrEqualTo(2));
        expect((lb - 0x1B).abs(), lessThanOrEqualTo(2));

        final (cr, cg, cb, ca) = pixelAt(mcRgba, 128, 64, 64);
        expect(ca, 255);
        expect((cr - 0xFF).abs(), lessThanOrEqualTo(2));
        expect((cg - 0x5F).abs(), lessThanOrEqualTo(2));
        expect(cb, lessThanOrEqualTo(2));

        final (rr, rg, rb, ra) = pixelAt(mcRgba, 128, 100, 64);
        expect(ra, 255);
        expect((rr - 0xF7).abs(), lessThanOrEqualTo(2));
        expect((rg - 0x9E).abs(), lessThanOrEqualTo(2));
        expect((rb - 0x1B).abs(), lessThanOrEqualTo(2));

        // Verify Visa has both #1A1F71 navy and #F7B600 gold pixels:
        final visaRgba = await rasterize('assets/icons/visa.svg', 128);
        var navyCount = 0;
        var goldCount = 0;
        for (var offset = 0; offset < visaRgba.lengthInBytes; offset += 4) {
          final r = visaRgba.getUint8(offset);
          final g = visaRgba.getUint8(offset + 1);
          final b = visaRgba.getUint8(offset + 2);
          final a = visaRgba.getUint8(offset + 3);
          if (a < 200) continue;
          if ((r - 0x1A).abs() <= 5 &&
              (g - 0x1F).abs() <= 5 &&
              (b - 0x71).abs() <= 5) {
            navyCount++;
          }
          if ((r - 0xF7).abs() <= 5 && (g - 0xB6).abs() <= 5 && b <= 5) {
            goldCount++;
          }
        }
        expect(navyCount, greaterThan(400));
        expect(goldCount, greaterThan(30));

        // docs/modules/asset-overview.md R7: Verify ceb.svg & pingan.svg are ~1:1 centered square emblems (not horizontal wordmarks):
        for (final emblemPath in const <String>[
          'assets/icons/banks/ceb.svg',
          'assets/icons/banks/pingan.svg',
        ]) {
          final emblemRgba = await rasterize(emblemPath, 128);
          var minX = 128;
          var maxX = -1;
          var minY = 128;
          var maxY = -1;
          var opaque = 0;
          for (var y = 0; y < 128; y++) {
            for (var x = 0; x < 128; x++) {
              final a = emblemRgba.getUint8((y * 128 + x) * 4 + 3);
              if (a > 32) {
                opaque++;
                if (x < minX) minX = x;
                if (x > maxX) maxX = x;
                if (y < minY) minY = y;
                if (y > maxY) maxY = y;
              }
            }
          }
          expect(opaque, greaterThan(2000), reason: emblemPath);
          final w = (maxX - minX + 1).toDouble();
          final h = (maxY - minY + 1).toDouble();
          expect(w / h, closeTo(1.0, 0.06), reason: emblemPath);
          expect((minX + maxX) / 2.0, closeTo(63.5, 2.5), reason: emblemPath);
          expect((minY + maxY) / 2.0, closeTo(63.5, 2.5), reason: emblemPath);
        }
      },
    );
  });

  group('Smart institution auto-matching & anti-false-positive guards', () {
    test(
      'auto-matches all 19 reviewed commercial banks, payment/card-network/social brands, and disambiguation rules 1–6',
      () {
        const expectedBankCases = <(String, String)>[
          ('中国银行储蓄卡', 'builtin:bank.boc'),
          ('中行外币卡', 'builtin:bank.boc'),
          ('BOC信用卡', 'builtin:bank.boc'),
          ('中国工商银行', 'builtin:bank.icbc'),
          ('工行牡丹卡', 'builtin:bank.icbc'),
          ('工商工资卡', 'builtin:bank.icbc'),
          ('ICBC储蓄卡', 'builtin:bank.icbc'),
          ('农业银行卡', 'builtin:bank.abc'),
          ('农行储蓄卡', 'builtin:bank.abc'),
          ('ABC信用卡', 'builtin:bank.abc'),
          ('中国建设银行', 'builtin:bank.ccb'),
          ('建行龙卡', 'builtin:bank.ccb'),
          ('交通银行信用卡', 'builtin:bank.bocom'),
          ('交行沃尔玛卡', 'builtin:bank.bocom'),
          ('交通储蓄卡', 'builtin:bank.bocom'),
          ('交通工资卡', 'builtin:bank.bocom'),
          ('交通信用卡', 'builtin:bank.bocom'),
          ('交通信用卡（公交联名）', 'builtin:bank.bocom'),
          ('中信银行白金卡', 'builtin:bank.citic'),
          ('招商银行一卡通', 'builtin:bank.cmb'),
          ('招行掌上生活', 'builtin:bank.cmb'),
          ('CMB信用卡', 'builtin:bank.cmb'),
          ('邮政储蓄工资卡', 'builtin:bank.psbc'),
          ('邮储银行', 'builtin:bank.psbc'),
          ('广发银行信用卡', 'builtin:bank.cgb'),
          ('光大银行阳光卡', 'builtin:bank.ceb'),
          ('民生银行储蓄卡', 'builtin:bank.cmbc'),
          ('平安银行白金卡', 'builtin:bank.pingan'),
          ('平安口袋', 'builtin:bank.pingan'),
          ('平安口袋银行', 'builtin:bank.pingan'),
          ('平安储蓄卡', 'builtin:bank.pingan'),
          ('平安工资卡', 'builtin:bank.pingan'),
          ('平安信用卡', 'builtin:bank.pingan'),
          ('华夏银行储蓄卡', 'builtin:bank.hxb'),
          ('浦发银行信用卡', 'builtin:bank.spdb'),
          ('兴业银行寰宇卡', 'builtin:bank.cib'),
          ('渤海银行储蓄卡', 'builtin:bank.bohai'),
          ('恒丰银行卡', 'builtin:bank.hengfeng'),
          ('浙商银行储蓄卡', 'builtin:bank.czbank'),
          ('众安银行', 'builtin:bank.zabank'),
          ('众安储蓄卡', 'builtin:bank.zabank'),
          ('众安', 'builtin:bank.zabank'),
          ('ZA Bank', 'builtin:bank.zabank'),
          ('ZABank', 'builtin:bank.zabank'),
          ('za bank 港币户', 'builtin:bank.zabank'),
          ('微信零钱通', 'wechat_pay'),
          ('支付宝钱包', 'alipay'),
          ('花呗', 'huabei'),
          ('支付宝花呗', 'huabei'),
          ('京东白条', 'baitiao'),
          ('白条', 'baitiao'),
          ('PayPal', 'paypal_intl'),
          ('paypal美金户', 'paypal_intl'),
          ('余额宝', 'builtin:pay.yuebao'),
          ('支付宝余额宝', 'builtin:pay.yuebao'),
          ('数字人民币', 'builtin:pay.ecny'),
          ('e-cny', 'builtin:pay.ecny'),
          ('E-CNY硬钱包', 'builtin:pay.ecny'),
          ('云闪付', 'builtin:pay.yunshanfu'),
          ('银联云闪付', 'builtin:pay.yunshanfu'),
          ('银联', 'unionpay'),
          ('银联卡', 'unionpay'),
          ('UnionPay', 'unionpay'),
          ('京东', 'builtin:pay.jd'),
          ('京东金融', 'builtin:pay.jd'),
          ('京东钱包', 'builtin:pay.jd'),
          ('京东小金库', 'builtin:pay.jd'),
          ('美团', 'builtin:pay.meituan'),
          ('美团钱包', 'builtin:pay.meituan'),
          ('美团生活费', 'builtin:pay.meituan'),
          ('Visa信用卡', 'builtin:pay.visa'),
          ('VISA卡', 'builtin:pay.visa'),
          ('万事达卡', 'builtin:pay.mastercard'),
          ('Mastercard白金卡', 'builtin:pay.mastercard'),
          ('抖音零钱', 'builtin:social.douyin'),
          ('小红书钱包', 'builtin:social.xiaohongshu'),
          // Rule 5: Specific bank beats card network when both appear:
          ('招行Visa信用卡', 'builtin:bank.cmb'),
          ('工行万事达信用卡', 'builtin:bank.icbc'),
          ('中行Mastercard白金卡', 'builtin:bank.boc'),
          ('建行银联储蓄卡', 'builtin:bank.ccb'),
          ('众安Visa卡', 'builtin:bank.zabank'),
        ];

        for (final (name, expectedKey) in expectedBankCases) {
          final v = resolveAssetVisual(name: name, assetType: AssetType.normal);
          expect(v.iconKey, expectedKey, reason: 'Failed for "$name"');
          expect(v.svgAssetPath, isNotNull, reason: 'Missing SVG for "$name"');
        }

        // Verify exact default colors on newly added/upgraded icons:
        expect(
          resolveAssetVisual(
            name: '众安银行',
            assetType: AssetType.normal,
          ).colorHex,
          '#00CF9A',
        );
        expect(
          resolveAssetVisual(name: '花呗', assetType: AssetType.credit).colorHex,
          '#30B4FF',
        );
        expect(
          resolveAssetVisual(
            name: '京东白条',
            assetType: AssetType.credit,
          ).colorHex,
          '#D12C28',
        );
        expect(
          resolveAssetVisual(
            name: 'PayPal',
            assetType: AssetType.normal,
          ).colorHex,
          '#179BD7',
        );
        expect(
          resolveAssetVisual(name: '银联卡', assetType: AssetType.normal).colorHex,
          '#ED171F',
        );
        expect(
          resolveAssetVisual(name: '余额宝', assetType: AssetType.normal).colorHex,
          '#F15A4A',
        );
        expect(
          resolveAssetVisual(
            name: '数字人民币',
            assetType: AssetType.normal,
          ).colorHex,
          '#275FF5',
        );
        expect(
          resolveAssetVisual(name: '云闪付', assetType: AssetType.normal).colorHex,
          '#3366CC',
        );
        expect(
          resolveAssetVisual(name: '京东', assetType: AssetType.normal).colorHex,
          '#FF1010',
        );
        expect(
          resolveAssetVisual(name: '美团', assetType: AssetType.normal).colorHex,
          '#FF8E12',
        );
        expect(
          resolveAssetVisual(
            name: 'Visa信用卡',
            assetType: AssetType.credit,
          ).colorHex,
          '#1A1F71',
        );
        expect(
          resolveAssetVisual(
            name: '万事达卡',
            assetType: AssetType.credit,
          ).colorHex,
          '#EB001B',
        );

        // Calibrated regional city/rural commercial banks now auto-match their
        // bundled vector emblems & brand colors, while non-bank regulators /
        // associations (`pbc`, `china-cba`, `csrc`) and unbundled mainland
        // policy/private banks (`农业发展银行`, `微众银行`, `网商银行`, `苏宁银行`, etc.)
        // strictly return null without false-matching another bank:
        expect(
          resolveAssetVisual(
            name: '上海银行储蓄卡',
            assetType: AssetType.normal,
          ).iconKey,
          'builtin:bank-icon.bosc',
        );
        expect(
          resolveAssetVisual(
            name: '宁波银行信用卡',
            assetType: AssetType.credit,
          ).iconKey,
          'builtin:bank-icon.nbcb',
        );
        expect(
          resolveAssetVisual(
            name: '北京银行工资卡',
            assetType: AssetType.normal,
          ).iconKey,
          'builtin:bank-icon.bankofbeijing',
        );
        for (final nonAuto in const <String>[
          '证监会',
          '中国银行业协会',
          '中国人民银行',
          '人民银行',
          '央行',
          '中国农业发展银行',
          '农业发展银行',
          '农发行',
          '微众银行',
          '网商银行',
          '新网银行',
          '苏宁银行',
          '苏商银行',
          '百信银行',
          '北京中关村银行',
          '上海华瑞银行',
          '重庆富民银行',
          '温州民商银行',
          '天津金城银行',
          '辽宁振兴银行',
          '嘉兴银行',
          '晋中银行',
          '汉中银行',
        ]) {
          expect(
            matchReviewedInstitution(nonAuto, assetType: AssetType.normal),
            isNull,
            reason: 'Non-bundled or regulator "$nonAuto" must not false-match',
          );
          expect(
            matchReviewedInstitution(nonAuto, isBankCardMemo: true),
            isNull,
            reason:
                'Non-bundled or regulator "$nonAuto" must not false-match on BankCard',
          );
        }

        // Anti-false-positive disambiguation checks (Rules 1–6):
        // Rule 1: 朝朝宝 & 理财 keep wealth
        expect(
          resolveAssetVisual(name: '朝朝宝', assetType: AssetType.normal).iconKey,
          'wealth',
        );
        expect(
          resolveAssetVisual(name: '稳健理财', assetType: AssetType.normal).iconKey,
          'wealth',
        );
        // Rule 2: 外币, 美元, 港币, 日元, 欧元 keep currency_exchange
        for (final fx in const <String>['外币户', '美元账户', '港币户', '日元信封', '欧元卡']) {
          expect(
            resolveAssetVisual(name: fx, assetType: AssetType.normal).iconKey,
            'currency_exchange',
            reason: 'FX "$fx" should keep currency_exchange',
          );
        }
        // Rule 3: 美团月付 keeps credit_line
        expect(
          resolveAssetVisual(name: '美团月付', assetType: AssetType.credit).iconKey,
          'credit_line',
        );
        // Rule 4: 京东e卡 (case-insensitive) keeps gift_card
        expect(
          resolveAssetVisual(name: '京东e卡', assetType: AssetType.normal).iconKey,
          'gift_card',
        );
        expect(
          resolveAssetVisual(name: '京东E卡', assetType: AssetType.normal).iconKey,
          'gift_card',
        );
        // Rule 6: 保险箱 matches safe_box while 平安保险 / 众安保险 still matches insurance
        expect(
          resolveAssetVisual(name: '保险箱', assetType: AssetType.normal).iconKey,
          'safe_box',
        );
        expect(
          resolveAssetVisual(
            name: '家庭保险箱',
            assetType: AssetType.normal,
          ).iconKey,
          'safe_box',
        );
        expect(
          resolveAssetVisual(name: '平安保险', assetType: AssetType.normal).iconKey,
          'insurance',
        );
        expect(
          resolveAssetVisual(name: '平安证券', assetType: AssetType.normal).iconKey,
          'stock',
        );
        // Bare '平安' / '交通' without banking context must NOT auto-match bank logos on assets,
        // while bank card memos (isBankCardMemo: true) still match their reviewed bank.
        expect(
          matchReviewedInstitution('平安', assetType: AssetType.normal),
          isNull,
        );
        expect(
          matchReviewedInstitution('平安', isBankCardMemo: true)?.iconKey,
          'builtin:bank.pingan',
        );
        expect(
          matchReviewedInstitution('交通', assetType: AssetType.normal),
          isNull,
        );
        expect(
          matchReviewedInstitution('交通', isBankCardMemo: true)?.iconKey,
          'builtin:bank.bocom',
        );
        expect(
          resolveAssetVisual(
            name: '平安保险重疾险',
            assetType: AssetType.normal,
          ).iconKey,
          'insurance',
        );
        expect(
          resolveAssetVisual(name: '众安保险', assetType: AssetType.normal).iconKey,
          'insurance',
        );
        expect(
          resolveAssetVisual(
            name: '市政交通卡',
            assetType: AssetType.normal,
          ).iconKey,
          'stored_card',
        );
        for (final transitCard in const <String>[
          '交通卡',
          '市政交通卡',
          '上海公共交通卡',
          '地铁交通卡',
          '交通出行卡',
          '交通公交卡',
        ]) {
          expect(
            matchReviewedInstitution(transitCard, assetType: AssetType.normal),
            isNull,
            reason: 'Transit card "$transitCard" must not auto-match BOCOM',
          );
        }
        expect(
          resolveAssetVisual(
            name: '华夏基金定投',
            assetType: AssetType.normal,
          ).iconKey,
          'fund',
        );
        expect(
          resolveAssetVisual(
            name: '广发基金账户',
            assetType: AssetType.normal,
          ).iconKey,
          'stock',
        );
        expect(
          resolveAssetVisual(
            name: '招商证券股票户',
            assetType: AssetType.normal,
          ).iconKey,
          'stock',
        );
        // Debt accounts never auto-match bank logos:
        expect(
          resolveAssetVisual(
            name: '借给小李(招行转账)',
            assetType: AssetType.debt,
            subType: AssetType.debtLend,
          ).iconKey,
          'lend',
        );
        // Substring ASCII words & short ambiguous English words never false-match:
        for (final word in const <String>[
          'abcde',
          'MacBook',
          'cibcCard',
          'advisable',
          'some-cny',
          'boy',
          'Bob',
          'tf',
          'TF卡',
          'sc',
        ]) {
          expect(
            matchReviewedInstitution(word, assetType: AssetType.normal),
            isNull,
            reason: 'Substring "$word" must not match ASCII bank/payment code',
          );
        }
      },
    );

    test(
      'calibrates all 210 bundled banks, colloquial *银 / regional city & rural bank short names, Chinese no-space prefixes, HK/Macau/TW Traditional Chinese, BankCard memo disambiguation, and anti-false-positive boundaries',
      () {
        // 1. Pairwise superstring-priority invariant across all 210 calibrated banks:
        expect(calibratedBankCjkKeywords.length, 210);
        expect(calibratedBankCjkKeywords.map((e) => e.$1).toSet().length, 210);
        final flatRules = <(int, String, String)>[];
        var ruleIdx = 0;
        for (final (ref, kws) in calibratedBankCjkKeywords) {
          expect(
            BankIconCatalog.bundled.descriptorFor(ref),
            isNotNull,
            reason: 'Unknown bank ref $ref',
          );
          for (final kw in kws) {
            flatRules.add((ruleIdx++, ref, kw));
          }
        }
        for (final (idxA, refA, kwA) in flatRules) {
          for (final (idxB, refB, kwB) in flatRules) {
            if (refA == refB) continue;
            if (kwB.contains(kwA)) {
              expect(
                idxB,
                lessThan(idxA),
                reason:
                    'Superstring "$kwB" ($refB) must precede substring "$kwA" ($refA)',
              );
            }
          }
        }

        // 2. Every one of the 210 calibrated banks matches its displayName and all CJK keywords
        //    (only the 3 non-bank regulator/association emblems are excluded):
        const nonAutoCatalogRefs = <String>{
          'builtin:bank-icon.pbc',
          'builtin:bank-icon.china-cba',
          'builtin:bank-icon.csrc',
        };
        expect(
          BankIconCatalog.bundled.entries.length - nonAutoCatalogRefs.length,
          210,
        );
        for (final desc in BankIconCatalog.bundled.entries) {
          if (nonAutoCatalogRefs.contains(desc.reference)) continue;
          final assetMatch = matchReviewedInstitution(
            desc.displayName,
            assetType: AssetType.normal,
          );
          expect(
            assetMatch?.iconKey,
            desc.reference,
            reason: 'displayName "${desc.displayName}" should match',
          );
          expect(assetMatch?.colorHex, desc.defaultColorHex);

          final cardVisual = resolveBankCardVisual(
            cardName: '${desc.displayName}储蓄卡',
            cardType: BankCardType.debit,
          );
          expect(cardVisual.isInstitutionMatched, isTrue);
          expect(cardVisual.visual.iconKey, desc.reference);
          expect(cardVisual.visual.colorHex, desc.defaultColorHex);
        }

        // 3. Colloquial domestic bank abbreviations, *银 prefixes, city commercial banks,
        //    rural commercial banks / provincial credit unions, foreign banks & IME full-width:
        const calibratedCases = <(String, String)>[
          // National bank colloquialisms, *银 prefixes & card/app brands
          ('工银储蓄卡', 'builtin:bank.icbc'),
          ('我的工银卡', 'builtin:bank.icbc'),
          ('工银e生活', 'builtin:bank.icbc'),
          ('工银亚洲港币卡', 'builtin:bank.icbc'),
          ('农银信用卡', 'builtin:bank.abc'),
          ('金穗借记卡', 'builtin:bank.abc'),
          ('中银长城信用卡', 'builtin:bank.boc'),
          ('香港(中银)', 'builtin:bank.boc'),
          ('香港中银港币户', 'builtin:bank.boc'),
          ('BOCHK储蓄户', 'builtin:bank.boc'),
          ('建银储蓄卡', 'builtin:bank.ccb'),
          ('建行生活卡', 'builtin:bank.ccb'),
          ('龙卡白金信用卡', 'builtin:bank.ccb'),
          ('交银信用卡', 'builtin:bank.bocom'),
          ('买单吧白金卡', 'builtin:bank.bocom'),
          ('中邮储工资卡', 'builtin:bank.psbc'),
          ('中邮银行储蓄卡', 'builtin:bank.psbc'),
          ('邮银绿卡', 'builtin:bank.psbc'),
          ('邮政存折', 'builtin:bank.psbc'),
          ('招银白金信用卡', 'builtin:bank.cmb'),
          ('主卡·招银', 'builtin:bank.cmb'),
          ('信银国际港币户', 'builtin:bank.citic'),
          ('信银信用卡', 'builtin:bank.citic'),
          ('动卡空间', 'builtin:bank.citic'),
          ('CNCB信用卡', 'builtin:bank.citic'),
          ('兴银寰宇人生卡', 'builtin:bank.cib'),
          ('好兴动信用卡', 'builtin:bank.cib'),
          ('浦银白金卡', 'builtin:bank.spdb'),
          ('浦大喜奔信用卡', 'builtin:bank.spdb'),
          ('上海浦发银行卡', 'builtin:bank.spdb'),
          ('民银信用卡', 'builtin:bank.cmbc'),
          ('全民生活卡', 'builtin:bank.cmbc'),
          ('阳光惠生活', 'builtin:bank.ceb'),
          ('广东发展银行信用卡', 'builtin:bank.cgb'),
          ('发现精彩信用卡', 'builtin:bank.cgb'),
          ('平银储蓄卡', 'builtin:bank.pingan'),
          ('深发展工资卡', 'builtin:bank.pingan'),
          ('深圳发展银行', 'builtin:bank.pingan'),
          ('华彩生活信用卡', 'builtin:bank.hxb'),
          ('浙银储蓄卡', 'builtin:bank.czbank'),
          ('渤银储蓄卡', 'builtin:bank.bohai'),

          // Regional city commercial banks & colloquialisms
          ('上海银行白金卡', 'builtin:bank-icon.bosc'),
          ('上银信用卡', 'builtin:bank-icon.bosc'),
          ('上银美好生活', 'builtin:bank-icon.bosc'),
          ('北京银行储蓄卡', 'builtin:bank-icon.bankofbeijing'),
          ('北银工资卡', 'builtin:bank-icon.bankofbeijing'),
          ('掌上京彩', 'builtin:bank-icon.bankofbeijing'),
          ('江苏银行储蓄卡', 'builtin:bank-icon.jsbchina'),
          ('苏银白金卡', 'builtin:bank-icon.jsbchina'),
          ('宁波银行白金卡', 'builtin:bank-icon.nbcb'),
          ('宁银信用卡', 'builtin:bank-icon.nbcb'),
          ('甬行储蓄卡', 'builtin:bank-icon.nbcb'),
          ('宁波通商银行', 'builtin:bank-icon.ncbank'),
          ('南京银行储蓄卡', 'builtin:bank-icon.njcb'),
          ('南银借记卡', 'builtin:bank-icon.njcb'),
          ('你好银行', 'builtin:bank-icon.njcb'),
          ('杭州银行工资卡', 'builtin:bank-icon.hzbank'),
          ('杭银信用卡', 'builtin:bank-icon.hzbank'),
          ('杭州联合银行', 'builtin:bank-icon.urcb'),
          ('杭联银行储蓄卡', 'builtin:bank-icon.urcb'),
          ('苏州银行工资卡', 'builtin:bank-icon.suzhoubank'),
          ('成都银行储蓄卡', 'builtin:bank-icon.bocd'),
          ('四川天府银行', 'builtin:bank-icon.tf'),
          ('天府银行储蓄卡', 'builtin:bank-icon.tf'),
          ('重庆银行储蓄卡', 'builtin:bank-icon.cqcbank'),
          ('重银信用卡', 'builtin:bank-icon.cqcbank'),
          ('重庆三峡银行', 'builtin:bank-icon.ccqtgb'),
          ('三峡银行储蓄卡', 'builtin:bank-icon.ccqtgb'),
          ('天津银行工资卡', 'builtin:bank-icon.bankoftianjin'),
          ('广州银行信用卡', 'builtin:bank-icon.gzcb'),
          ('东莞银行储蓄卡', 'builtin:bank-icon.dongguanbank'),
          ('广东华兴银行', 'builtin:bank-icon.ghbank'),
          ('华兴银行储蓄卡', 'builtin:bank-icon.ghbank'),
          ('广东南粤银行', 'builtin:bank-icon.gdnybank'),
          ('南粤银行储蓄卡', 'builtin:bank-icon.gdnybank'),
          ('珠海华润银行', 'builtin:bank-icon.crbank'),
          ('长沙银行芙蓉卡', 'builtin:bank-icon.cscb'),
          ('快乐e行', 'builtin:bank-icon.cscb'),
          ('郑州银行储蓄卡', 'builtin:bank-icon.zzbank'),
          ('郑银储蓄卡', 'builtin:bank-icon.zzbank'),
          ('中原银行借记卡', 'builtin:bank-icon.zybank'),
          ('青岛银行信用卡', 'builtin:bank-icon.qdccb'),
          ('青银储蓄卡', 'builtin:bank-icon.qdccb'),
          ('齐鲁银行储蓄卡', 'builtin:bank-icon.qlbchina'),
          ('齐商银行储蓄卡', 'builtin:bank-icon.qsbank'),
          ('济宁银行储蓄卡', 'builtin:bank-icon.jn-bank'),
          ('厦门银行储蓄卡', 'builtin:bank-icon.xmbankonline'),
          ('厦行工资卡', 'builtin:bank-icon.xmbankonline'),
          ('厦银借记卡', 'builtin:bank-icon.xmbankonline'),
          ('厦门国际银行', 'builtin:bank-icon.xib'),
          ('福建海峡银行', 'builtin:bank-icon.fjhxbank'),
          ('海峡银行储蓄卡', 'builtin:bank-icon.fjhxbank'),
          ('徽商银行黄山卡', 'builtin:bank-icon.hsbank'),
          ('徽行储蓄卡', 'builtin:bank-icon.hsbank'),
          ('徽银信用卡', 'builtin:bank-icon.hsbank'),
          ('江西银行储蓄卡', 'builtin:bank-icon.jx-bank'),
          ('南昌银行旧卡', 'builtin:bank-icon.jx-bank'),
          ('汉口银行工资卡', 'builtin:bank-icon.hkbchina'),
          ('武汉众邦银行', 'builtin:bank-icon.z-bank'),
          ('众邦储蓄户', 'builtin:bank-icon.z-bank'),
          ('三湘银行定存户', 'builtin:bank-icon.csxbank'),
          ('哈尔滨银行储蓄卡', 'builtin:bank-icon.hrbb'),
          ('哈银信用卡', 'builtin:bank-icon.hrbb'),
          ('哈行储蓄卡', 'builtin:bank-icon.hrbb'),
          ('盛京银行玫瑰卡', 'builtin:bank-icon.shengjingbank'),
          ('大连银行储蓄卡', 'builtin:bank-icon.bankofdl'),
          ('西安银行工资卡', 'builtin:bank-icon.xacbank'),
          ('长安银行储蓄卡', 'builtin:bank-icon.ccabchina'),
          ('广西北部湾银行', 'builtin:bank-icon.bankofbbg'),
          ('北部湾银行储蓄卡', 'builtin:bank-icon.bankofbbg'),
          ('桂林银行储蓄卡', 'builtin:bank-icon.guilinbank'),
          ('富滇银行储蓄卡', 'builtin:bank-icon.fudian'),
          ('贵阳银行工资卡', 'builtin:bank-icon.bankgy'),
          ('贵州银行储蓄卡', 'builtin:bank-icon.bgzchina'),
          ('兰州银行百合卡', 'builtin:bank-icon.lzbank'),
          ('甘肃银行储蓄卡', 'builtin:bank-icon.gsbankchina'),
          ('乌鲁木齐银行储蓄卡', 'builtin:bank-icon.uccb'),
          ('库尔勒银行储蓄卡', 'builtin:bank-icon.xjkccb'),
          ('稠州银行商卡', 'builtin:bank-icon.czcb'),
          ('民泰银行储蓄卡', 'builtin:bank-icon.mintaibank'),
          ('泰隆银行小微卡', 'builtin:bank-icon.zjtlcb'),
          ('长江银行储蓄卡', 'builtin:bank-icon.cjccb'),
          ('乐山银行储蓄卡', 'builtin:bank-icon.lsccb'),
          ('绵阳银行储蓄卡', 'builtin:bank-icon.mycc'),
          ('曲靖银行储蓄卡', 'builtin:bank-icon.qjccb'),

          // Rural commercial banks & provincial rural credit unions
          ('上海农商银行', 'builtin:bank-icon.srcb'),
          ('上海农商行', 'builtin:bank-icon.srcb'),
          ('沪农商工资卡', 'builtin:bank-icon.srcb'),
          ('沪农商行', 'builtin:bank-icon.srcb'),
          ('北京农商行', 'builtin:bank-icon.bjrcb'),
          ('京农商储蓄卡', 'builtin:bank-icon.bjrcb'),
          ('重庆农商银行', 'builtin:bank-icon.cqrcb'),
          ('渝农商行储蓄卡', 'builtin:bank-icon.cqrcb'),
          ('天津滨海农商行', 'builtin:bank-icon.tjbhb'),
          ('滨海农商银行', 'builtin:bank-icon.tjbhb'),
          ('天津农商银行', 'builtin:bank-icon.trcbank'),
          ('津农商储蓄卡', 'builtin:bank-icon.trcbank'),
          ('广州农商银行', 'builtin:bank-icon.grcbank'),
          ('广东农商行', 'builtin:bank-icon.grcbank'),
          ('穗农商储蓄卡', 'builtin:bank-icon.grcbank'),
          ('东莞农商银行', 'builtin:bank-icon.drcbank'),
          ('莞农商储蓄卡', 'builtin:bank-icon.drcbank'),
          ('佛山顺德农商银行', 'builtin:bank-icon.sdebank'),
          ('顺德农商行', 'builtin:bank-icon.sdebank'),
          ('佛山南海农商银行', 'builtin:bank-icon.nanhaibank'),
          ('南海农商行', 'builtin:bank-icon.nanhaibank'),
          ('佛山农商银行', 'builtin:bank-icon.foshanbank'),
          ('常熟农商银行', 'builtin:bank-icon.csrcbank'),
          ('常熟银行储蓄卡', 'builtin:bank-icon.csrcbank'),
          ('常农商行', 'builtin:bank-icon.csrcbank'),
          ('无锡农商银行', 'builtin:bank-icon.wrcb'),
          ('无锡银行工资卡', 'builtin:bank-icon.wrcb'),
          ('锡农商卡', 'builtin:bank-icon.wrcb'),
          ('江阴农商银行', 'builtin:bank-icon.jybank'),
          ('江阴银行储蓄卡', 'builtin:bank-icon.jybank'),
          ('昆山农商银行', 'builtin:bank-icon.ksrcb'),
          ('浙江农信丰收卡', 'builtin:bank-icon.zj96596'),
          ('浙农信储蓄卡', 'builtin:bank-icon.zj96596'),
          ('浙江农商联合银行', 'builtin:bank-icon.zj96596'),
          ('丰收互联', 'builtin:bank-icon.zj96596'),
          ('山东农信社保卡', 'builtin:bank-icon.sdnxs'),
          ('鲁农信储蓄卡', 'builtin:bank-icon.sdnxs'),
          ('湖南农信储蓄卡', 'builtin:bank-icon.hnnxs'),
          ('湘农信卡', 'builtin:bank-icon.hnnxs'),
          ('广西农信桂盛卡', 'builtin:bank-icon.gx966888'),
          ('桂农信储蓄卡', 'builtin:bank-icon.gx966888'),
          ('广西农商联合银行', 'builtin:bank-icon.gx966888'),

          // Policy & foreign / HK / Macau / Taiwan banks
          ('国开行助学户', 'builtin:bank-icon.cdb'),
          ('进出口银行', 'builtin:bank-icon.eximbank'),
          ('中德银行储蓄户', 'builtin:bank-icon.sgb'),
          ('汇丰银行港币户', 'builtin:bank-icon.hsbc'),
          ('香港汇丰One', 'builtin:bank-icon.hsbc'),
          ('HSBC Premier', 'builtin:bank-icon.hsbc'),
          ('恒生银行储蓄户', 'builtin:bank-icon.hangseng'),
          ('恒生信用卡', 'builtin:bank-icon.hangseng'),
          ('渣打优先理财卡', 'builtin:bank-icon.sc'),
          ('Standard Chartered HK', 'builtin:bank-icon.sc'),
          ('花旗美元户', 'builtin:bank-icon.citibank'),
          ('Citibank Checking', 'builtin:bank-icon.citibank'),
          ('东亚银行信用卡', 'builtin:bank-icon.hkbea'),
          ('东亚储蓄卡', 'builtin:bank-icon.hkbea'),
          ('星展银行多币户', 'builtin:bank-icon.dbs'),
          ('DBS Treasure', 'builtin:bank-icon.dbs'),
          ('华侨永亨港币户', 'builtin:bank-icon.ocbc'),
          ('大华银行新币户', 'builtin:bank-icon.uobchina'),
          ('UOB One Account', 'builtin:bank-icon.uobchina'),
          ('南商银行储蓄卡', 'builtin:bank-icon.ncbchina'),
          ('富邦华一储蓄卡', 'builtin:bank-icon.fubonchina'),
          ('国泰世华台币户', 'builtin:bank-icon.cathaybk'),
          ('法国兴业银行储蓄卡', 'builtin:bank-icon.societegenerale'),
          ('法兴银行欧元卡', 'builtin:bank-icon.societegenerale'),
          ('法兴储蓄卡', 'builtin:bank-icon.societegenerale'),
          ('宇宙行工资卡', 'builtin:bank.icbc'),
          ('员工工行卡', 'builtin:bank.icbc'),
          ('建行龙支付', 'builtin:bank.ccb'),
          ('龙支付钱包', 'builtin:bank.ccb'),
          ('兴业生活信用卡', 'builtin:bank.cib'),
          ('光银储蓄卡', 'builtin:bank.ceb'),
          ('进出口行储蓄户', 'builtin:bank-icon.eximbank'),
          ('口行储蓄户', 'builtin:bank-icon.eximbank'),
          ('口行', 'builtin:bank-icon.eximbank'),
          ('浙农商储蓄卡', 'builtin:bank-icon.zj96596'),
          ('丰收借记卡', 'builtin:bank-icon.zj96596'),
          ('鲁农商储蓄卡', 'builtin:bank-icon.sdnxs'),
          ('湘农商储蓄卡', 'builtin:bank-icon.hnnxs'),
          ('桂农商储蓄卡', 'builtin:bank-icon.gx966888'),
          ('瑞银储蓄户', 'builtin:bank-icon.ubs'),
          ('德银储蓄户', 'builtin:bank-icon.chinadb'),
          ('美银储蓄卡', 'builtin:bank-icon.bankofamerica'),
          ('BOA信用卡', 'builtin:bank-icon.bankofamerica'),
          ('BoA Checking', 'builtin:bank-icon.bankofamerica'),
          ('大华储蓄卡', 'builtin:bank-icon.uobchina'),
          ('华侨储蓄卡', 'builtin:bank-icon.ocbc'),
          ('南洋商业储蓄卡', 'builtin:bank-icon.ncbchina'),
          ('南商储蓄卡', 'builtin:bank-icon.ncbchina'),
          ('三菱银行储蓄户', 'builtin:bank-icon.mufg'),
          ('KB国民银行储蓄卡', 'builtin:bank-icon.kbstarchina'),
          ('TCCB储蓄卡', 'builtin:bank-icon.bankoftianjin'),
          ('BQD储蓄卡', 'builtin:bank-icon.qdccb'),
          ('BEA信用卡', 'builtin:bank-icon.hkbea'),
          ('招行山姆联名卡', 'builtin:bank.cmb'),
          ('平安银行车险信用卡', 'builtin:bank.pingan'),

          // Issuing bank beats card network across regional & foreign banks too
          ('上海银行万事达白金卡', 'builtin:bank-icon.bosc'),
          ('宁波银行Visa全币卡', 'builtin:bank-icon.nbcb'),
          ('常熟农商行银联卡', 'builtin:bank-icon.csrcbank'),
          ('汇丰Mastercard信用卡', 'builtin:bank-icon.hsbc'),
          ('渣打Visa白金卡', 'builtin:bank-icon.sc'),

          // Digital RMB (e-CNY), payment tools, card networks, social & IME full-width
          ('数币钱包', 'builtin:pay.ecny'),
          ('工行数字人民币', 'builtin:pay.ecny'),
          ('建行数币钱包', 'builtin:pay.ecny'),
          ('中行e-CNY硬钱包', 'builtin:pay.ecny'),
          ('ｅ-ＣＮＹ硬钱包', 'builtin:pay.ecny'),
          ('财付通零钱', 'wechat_pay'),
          ('WXPay零钱', 'wechat_pay'),
          ('维萨全币种卡', 'builtin:pay.visa'),
          ('威士白金卡', 'builtin:pay.visa'),
          ('ＶＩＳＡ信用卡', 'builtin:pay.visa'),
          ('ＩＣＢＣ储蓄卡', 'builtin:bank.icbc'),
          ('万事顺借记卡', 'builtin:pay.mastercard'),
          ('Maestro借记卡', 'builtin:pay.mastercard'),
          ('GitHub Sponsors', 'builtin:social.github'),
          ('Telegram钱包', 'builtin:social.telegram'),
          ('电报钱包', 'builtin:social.telegram'),

          // Misidentified `jnbank` (`江南农商银行` #9B2021) vs `jn-bank` (`济宁银行` #F8A700)
          ('江南农商银行', 'builtin:bank-icon.jnbank'),
          ('江南农商储蓄卡', 'builtin:bank-icon.jnbank'),
          ('江苏江南农村商业银行', 'builtin:bank-icon.jnbank'),
          ('江南银行借记卡', 'builtin:bank-icon.jnbank'),
          ('JNBANK储蓄卡', 'builtin:bank-icon.jnbank'),
          ('JN-BANK储蓄卡', 'builtin:bank-icon.jn-bank'),

          // Chinese no-space prefixes before `*银`, `*行` & card series
          ('个人招银信用卡', 'builtin:bank.cmb'),
          ('工资上银卡', 'builtin:bank-icon.bosc'),
          ('家庭中银储蓄卡', 'builtin:bank.boc'),
          ('备用工银卡', 'builtin:bank.icbc'),
          ('个人工银卡', 'builtin:bank.icbc'),
          ('香港瑞银储蓄户', 'builtin:bank-icon.ubs'),
          ('美国美银储蓄卡', 'builtin:bank-icon.bankofamerica'),
          ('备用北银卡', 'builtin:bank-icon.bankofbeijing'),
          ('工资甬行卡', 'builtin:bank-icon.nbcb'),
          ('个人厦行卡', 'builtin:bank-icon.xmbankonline'),
          ('备用徽行卡', 'builtin:bank-icon.hsbank'),
          ('安徽徽行卡', 'builtin:bank-icon.hsbank'),
          ('个人口行户', 'builtin:bank-icon.eximbank'),
          ('个人龙卡信用卡', 'builtin:bank.ccb'),
          ('备用金穗借记卡', 'builtin:bank.abc'),
          ('老公交银卡', 'builtin:bank.bocom'),
          ('境外交银户', 'builtin:bank.bocom'),

          // Reformed provincial RCBs, historical city/rural names & card brands
          ('山东农村商业联合银行', 'builtin:bank-icon.sdnxs'),
          ('湖南农村商业联合银行', 'builtin:bank-icon.hnnxs'),
          ('湖南农商联合银行', 'builtin:bank-icon.hnnxs'),
          ('丰收卡', 'builtin:bank-icon.zj96596'),
          ('丰收信用卡', 'builtin:bank-icon.zj96596'),
          ('桂盛卡', 'builtin:bank-icon.gx966888'),
          ('桂盛信用卡', 'builtin:bank-icon.gx966888'),
          ('合肥农商银行', 'builtin:bank-icon.hfrcbc'),
          ('合肥农商储蓄卡', 'builtin:bank-icon.hfrcbc'),
          ('北京市商业银行', 'builtin:bank-icon.bankofbeijing'),
          ('东吴农村商业银行', 'builtin:bank-icon.suzhoubank'),
          ('东吴农商储蓄卡', 'builtin:bank-icon.suzhoubank'),
          ('牡丹卡', 'builtin:bank.icbc'),
          ('牡丹灵通卡', 'builtin:bank.icbc'),
          ('牡丹白金卡', 'builtin:bank.icbc'),
          ('牡丹准贷记卡', 'builtin:bank.icbc'),

          // Strict-banking-context regional / HK / TW stems omitting `'银行'`
          ('徽商储蓄卡', 'builtin:bank-icon.hsbank'),
          ('徽商信用卡', 'builtin:bank-icon.hsbank'),
          ('中原储蓄卡', 'builtin:bank-icon.zybank'),
          ('中原信用卡', 'builtin:bank-icon.zybank'),
          ('盛京储蓄卡', 'builtin:bank-icon.shengjingbank'),
          ('盛京信用卡', 'builtin:bank-icon.shengjingbank'),
          ('晋商储蓄卡', 'builtin:bank-icon.jshbank'),
          ('晋商信用卡', 'builtin:bank-icon.jshbank'),
          ('富滇储蓄卡', 'builtin:bank-icon.fudian'),
          ('富滇信用卡', 'builtin:bank-icon.fudian'),
          ('齐鲁储蓄卡', 'builtin:bank-icon.qlbchina'),
          ('齐鲁信用卡', 'builtin:bank-icon.qlbchina'),
          ('稠州储蓄卡', 'builtin:bank-icon.czcb'),
          ('稠州信用卡', 'builtin:bank-icon.czcb'),
          ('泰隆储蓄卡', 'builtin:bank-icon.zjtlcb'),
          ('泰隆信用卡', 'builtin:bank-icon.zjtlcb'),
          ('民泰储蓄卡', 'builtin:bank-icon.mintaibank'),
          ('民泰信用卡', 'builtin:bank-icon.mintaibank'),
          ('北部湾储蓄卡', 'builtin:bank-icon.bankofbbg'),
          ('北部湾信用卡', 'builtin:bank-icon.bankofbbg'),
          ('海峡储蓄卡', 'builtin:bank-icon.fjhxbank'),
          ('海峡信用卡', 'builtin:bank-icon.fjhxbank'),
          ('三峡储蓄卡', 'builtin:bank-icon.ccqtgb'),
          ('三峡信用卡', 'builtin:bank-icon.ccqtgb'),
          ('汉口储蓄卡', 'builtin:bank-icon.hkbchina'),
          ('汉口信用卡', 'builtin:bank-icon.hkbchina'),
          ('富邦储蓄卡', 'builtin:bank-icon.fubonchina'),
          ('富邦信用卡', 'builtin:bank-icon.fubonchina'),
          ('永丰储蓄卡', 'builtin:bank-icon.sinopac'),
          ('永丰信用卡', 'builtin:bank-icon.sinopac'),
          ('大新储蓄卡', 'builtin:bank-icon.dahsing'),
          ('大新信用卡', 'builtin:bank-icon.dahsing'),
          ('兆丰储蓄卡', 'builtin:bank-icon.megabank'),
          ('兆丰信用卡', 'builtin:bank-icon.megabank'),
          ('法国兴业信用卡', 'builtin:bank-icon.societegenerale'),
          ('法国兴业储蓄卡', 'builtin:bank-icon.societegenerale'),
          ('交银香港港币户', 'builtin:bank.bocom'),
          ('合作金库信用卡', 'builtin:bank-icon.tcb-bank'),
          ('合库储蓄卡', 'builtin:bank-icon.tcb-bank'),
          ('杭州联合储蓄卡', 'builtin:bank-icon.urcb'),
          ('厦门国际储蓄卡', 'builtin:bank-icon.xib'),
          ('华润储蓄卡', 'builtin:bank-icon.crbank'),
          ('澳门商业信用卡', 'builtin:bank-icon.bcm'),
          ('BCM信用卡', 'builtin:bank-icon.bcm'),
          ('济南商业银行', 'builtin:bank-icon.qlbchina'),
          ('北京商业银行', 'builtin:bank-icon.bankofbeijing'),
          ('外公交银卡', 'builtin:bank.bocom'),

          // Alipay `小荷包` & Mastercard `万事网联`
          ('小荷包', 'alipay'),
          ('情侣小荷包', 'alipay'),
          ('万事网联', 'builtin:pay.mastercard'),
          ('万事网联白金卡', 'builtin:pay.mastercard'),
          ('招行万事网联信用卡', 'builtin:bank.cmb'),

          // HK / Macau / TW Traditional Chinese inputs
          ('中銀香港', 'builtin:bank.boc'),
          ('家庭中銀儲蓄卡', 'builtin:bank.boc'),
          ('滙豐', 'builtin:bank-icon.hsbc'),
          ('匯豐', 'builtin:bank-icon.hsbc'),
          ('香港滙豐儲蓄戶', 'builtin:bank-icon.hsbc'),
          ('恆生銀行', 'builtin:bank-icon.hangseng'),
          ('恆生信用卡', 'builtin:bank-icon.hangseng'),
          ('恆生存摺', 'builtin:bank-icon.hangseng'),
          ('眾安銀行', 'builtin:bank.zabank'),
          ('東亞銀行', 'builtin:bank-icon.hkbea'),
          ('國泰世華', 'builtin:bank-icon.cathaybk'),
          ('永豐銀行', 'builtin:bank-icon.sinopac'),
          ('永豐儲蓄卡', 'builtin:bank-icon.sinopac'),
          ('永豐存摺', 'builtin:bank-icon.sinopac'),
          ('澳門商業銀行', 'builtin:bank-icon.bcm'),
          ('兆豐國際商業銀行', 'builtin:bank-icon.megabank'),
          ('兆豐存摺', 'builtin:bank-icon.megabank'),
          ('郵政存摺', 'builtin:bank.psbc'),
          ('合作金庫', 'builtin:bank-icon.tcb-bank'),
          ('合作金庫信用卡', 'builtin:bank-icon.tcb-bank'),
          ('合庫儲蓄卡', 'builtin:bank-icon.tcb-bank'),
          ('臺灣第一銀行', 'builtin:bank-icon.firstbank'),
          ('東吳農商銀行', 'builtin:bank-icon.suzhoubank'),
          ('無錫農商銀行', 'builtin:bank-icon.wrcb'),
          ('滿地可銀行', 'builtin:bank-icon.bmo'),
          ('貝寶', 'paypal_intl'),
          ('個人招銀信用卡', 'builtin:bank.cmb'),
          ('萬事達', 'builtin:pay.mastercard'),
          ('萬事網聯卡', 'builtin:pay.mastercard'),
          ('銀聯', 'unionpay'),
        ];

        for (final (name, expectedKey) in calibratedCases) {
          final v = resolveAssetVisual(name: name, assetType: AssetType.normal);
          expect(v.iconKey, expectedKey, reason: 'Failed for "$name"');
          expect(v.svgAssetPath, isNotNull, reason: 'Missing SVG for "$name"');
        }

        // Verify calibrated brand colors on highlight-fixed bank descriptors:
        expect(
          resolveAssetVisual(
            name: '渣打银行',
            assetType: AssetType.normal,
          ).colorHex,
          '#0070AF',
        );
        expect(
          resolveAssetVisual(
            name: '江苏银行',
            assetType: AssetType.normal,
          ).colorHex,
          '#005BAC',
        );
        expect(
          resolveAssetVisual(
            name: '上海农商银行',
            assetType: AssetType.normal,
          ).colorHex,
          '#00469B',
        );
        expect(
          resolveAssetVisual(
            name: '国家开发银行',
            assetType: AssetType.normal,
          ).colorHex,
          '#E50113',
        );
        expect(
          resolveAssetVisual(
            name: '江南农商银行',
            assetType: AssetType.normal,
          ).colorHex,
          '#9B2021',
        );
        expect(
          resolveAssetVisual(
            name: '济宁银行',
            assetType: AssetType.normal,
          ).colorHex,
          '#F8A700',
        );

        // 4. BankCard memos (`resolveBankCardVisual`) auto-match regional banks AND
        //    pure card networks (银联 / Visa / Mastercard), while issuing bank wins:
        final boscMemo = resolveBankCardVisual(
          cardName: '上海银行储蓄卡',
          cardType: BankCardType.debit,
        );
        expect(boscMemo.isInstitutionMatched, isTrue);
        expect(boscMemo.visual.iconKey, 'builtin:bank-icon.bosc');

        final boscMcMemo = resolveBankCardVisual(
          cardName: '上海银行Mastercard信用卡',
          cardType: BankCardType.credit,
        );
        expect(boscMcMemo.isInstitutionMatched, isTrue);
        expect(boscMcMemo.visual.iconKey, 'builtin:bank-icon.bosc');

        for (final (memoName, expectedNetKey) in const <(String, String)>[
          ('Visa全币种白金卡', 'builtin:pay.visa'),
          ('维萨信用卡', 'builtin:pay.visa'),
          ('威士信用卡', 'builtin:pay.visa'),
          ('万事达世界卡', 'builtin:pay.mastercard'),
          ('万事网联白金卡', 'builtin:pay.mastercard'),
          ('萬事達信用卡', 'builtin:pay.mastercard'),
          ('Maestro借记卡', 'builtin:pay.mastercard'),
          ('银联标准储蓄卡', 'unionpay'),
          ('銀聯借記卡', 'unionpay'),
          ('UnionPay借记卡', 'unionpay'),
        ]) {
          final netMemo = resolveBankCardVisual(
            cardName: memoName,
            cardType: BankCardType.credit,
          );
          expect(netMemo.isInstitutionMatched, isTrue, reason: memoName);
          expect(netMemo.visual.iconKey, expectedNetKey, reason: memoName);
        }

        // Non-bank names on BankCard memo (`isBankCardMemo: true` / `resolveBankCardVisual`)
        // must NOT bypass exclusions or falsely match a bank emblem:
        for (final nonBankMemo in const <String>[
          '微信绑定工资卡',
          '工行数字人民币',
          '交通卡',
          '北京交通一卡通',
          '上海公共交通卡',
          '上海交通大学校园卡',
          '上海交通大學校園卡',
          '交通大學飯卡',
          '华侨城联名卡',
          '華僑城聯名卡',
          '大华超市卡',
          '恒生电子工资卡',
          '恆生電子工資卡',
          '中信建投股东卡',
          '招商证券资金卡',
          '招商期貨',
          '廣發期貨',
          '中信期貨',
          '中信里昂',
          '中银国际',
          '招银国际',
          '交银国际',
          '建银国际',
          '国投瑞银',
          '汇丰晋信',
          '交银康联',
          '招商仁和',
          '兴业消费金融',
          '中银消费金融',
          '平安普惠',
          '美团借钱',
          '抖音借钱',
          '拿去花',
          '任性付',
          '平安医保卡',
          '平安车险卡',
          '平安養老險',
          '众安保险卡',
          '众安健康户',
          '民生超市购物卡',
          '民生超市充值户',
          '民生一卡通',
          '兴业太古汇会员卡',
          '兴业太古汇卡',
          '兴业太古汇储值户',
          '招商局食堂卡',
          '招商蛇口工资卡',
          '中信书店卡',
          '浙江工商大学一卡通',
          '中国农业大学一卡通',
          '城市建设一卡通',
          '交通门禁卡',
          '盛京医院工资卡',
          '三峡集团工资卡',
          '中原地产工资卡',
          '齐鲁制药工资卡',
          '华润万家卡',
          '华润燃气卡',
          '华南商业银行',
          '華南商業銀行',
          '湖南商业银行',
          '江西永丰农村商业银行',
          '永丰农商银行',
          '广西大新农村商业银行',
          '大新农商银行',
          '湖北三峡农村商业银行',
          '三峡农商银行',
          '中银富登村镇银行',
          '徽商村镇银行',
          '邮政快递充值卡',
          '员工银行卡',
          '网上银行',
          '农信银',
          '青银高速',
          '手工银饰',
          '大厦行政卡',
          '安徽行程垫付户',
          '海口行',
          '蛇口行',
          '窗口行',
          '周口行',
          '菜市口行',
          '磁器口行',
          '對口行',
          '風口行',
          '國信銀卡',
          '李寧銀卡',
          '凱德銀卡',
          '遼寧銀卡',
          '陝北銀卡',
          '綫上銀卡',
        ]) {
          final memoVisual = resolveBankCardVisual(
            cardName: nonBankMemo,
            cardType: BankCardType.debit,
          );
          expect(
            memoVisual.isInstitutionMatched,
            isFalse,
            reason:
                'Non-bank memo "$nonBankMemo" falsely matched "${memoVisual.visual.label}" (${memoVisual.visual.iconKey})',
          );
        }

        // 5. Adversarial compound *银 traps, city transit/social/supermarket cards,
        //    and expanded insurance / brokerage / credit-line / wealth sub-brands:
        for (final trap in const <String>[
          '员工银行卡',
          '员工银联卡',
          '福建银行卡',
          '新建银联卡',
          '公交银行卡',
          '网上银行',
          '掌上银行',
          '线上银联卡',
          '微信银行卡',
          '便民银行卡',
          '大厦银联卡',
          '美容沙龙卡',
          '邮政快递充值卡',
          '华侨城旅游卡',
          '大华超市购物卡',
          '恒生电子',
          '恒生科技',
          '东亚会员卡',
          '北京公交一卡通',
          '市政一卡通',
          '广州羊城通',
          '深圳通',
          '成都天府通',
          '武汉通',
          '八达通',
          '杭州市民卡',
          '苏州市民卡',
          '北京社保卡',
          '上海医保卡',
          '北京公积金',
          '中信百信储蓄卡',
          '百信储蓄卡',
          '瑞银信POS',
          '威士忌储值卡',
          '员工行程垫付户',
          '福建行程户',
          '公交行程卡',
          '安徽行程垫付户',
          '大厦行政卡',
          '出口行业',
          'Bea',
          'boa',
          '长安汽车车贷',
          '长安通公交卡',
          '华润万家购物卡',
          '中石油昆仑加油卡',
          '农信银',
          '农信银清算户',
          '青银高速',
          '青银铁路',
          '手工银饰',
          '手工銀飾',
          '線上銀聯卡',
          '綫上銀聯卡',
          '綫上銀卡',
          '郵政快遞充值卡',
          '员工银卡',
          '线上银卡',
          '公交银卡',
          '国美银卡',
          '物美银卡',
          '凯德银卡',
          '凱德銀卡',
          '遼寧銀卡',
          '陝北銀卡',
          '國信銀卡',
          '李寧銀卡',
          '城北银泰卡',
          '济南银座卡',
          '海口行',
          '蛇口行',
          '窗口行',
          '汉口行',
          '营口行',
          '五道口行',
          '周口行',
          '菜市口行',
          '磁器口行',
          '對口行',
          '風口行',
          '安徽行',
          '华侨城联名卡',
          '大华超市卡',
          '恒生电子工资卡',
          '浙江工商大学一卡通',
          '中国农业大学一卡通',
          '城市建设一卡通',
          '华南商业银行',
          '華南商業銀行',
          '湖南商业银行',
          '江西永丰农村商业银行',
          '永丰农商银行',
          '广西大新农村商业银行',
          '大新农商银行',
          '湖北三峡农村商业银行',
          '三峡农商银行',
          '中银富登村镇银行',
          '徽商村镇银行',
          'bcm',
          '牡丹江储蓄卡',
          '徽商',
          '中原',
          '三峡',
          '海峡',
          '大新',
          '永丰',
          '兆丰',
        ]) {
          final m = matchReviewedInstitution(trap, assetType: AssetType.normal);
          expect(
            m == null || m.iconKey == 'unionpay' || m.iconKey == 'wechat_pay',
            isTrue,
            reason:
                'Trap "$trap" falsely matched bank "${m?.displayName}" (${m?.iconKey})',
          );
          expect(
            m?.iconKey.startsWith('builtin:bank') ?? false,
            isFalse,
            reason: 'Trap "$trap" must never match a bank emblem',
          );
        }

        const expectedPresetDisambiguations = <(String, int, String)>[
          ('抖音月付', AssetType.credit, 'credit_line'),
          ('抖音放心借', AssetType.credit, 'credit_line'),
          ('抖音借钱', AssetType.credit, 'credit_line'),
          ('美团借钱', AssetType.credit, 'credit_line'),
          ('拿去花', AssetType.credit, 'credit_line'),
          ('携程拿去花', AssetType.credit, 'credit_line'),
          ('任性付', AssetType.credit, 'credit_line'),
          ('苏宁任性付', AssetType.credit, 'credit_line'),
          ('微信分付', AssetType.credit, 'credit_line'),
          ('兴业消费金融', AssetType.credit, 'credit_line'),
          ('興業消費金融', AssetType.credit, 'credit_line'),
          ('中银消费金融', AssetType.credit, 'credit_line'),
          ('苏银凯基消费金融', AssetType.credit, 'credit_line'),
          ('宁银消费金融', AssetType.credit, 'credit_line'),
          ('杭银消费金融', AssetType.credit, 'credit_line'),
          ('南银法巴消费金融', AssetType.credit, 'credit_line'),
          ('北银消费金融', AssetType.credit, 'credit_line'),
          ('哈银消费金融', AssetType.credit, 'credit_line'),
          ('招联好期贷', AssetType.credit, 'credit_line'),
          ('京东Ｅ卡', AssetType.normal, 'gift_card'),
          ('招行朝朝宝', AssetType.normal, 'wealth'),
          ('朝朝盈', AssetType.normal, 'wealth'),
          ('余利宝', AssetType.normal, 'wealth'),
          ('微信理财通', AssetType.normal, 'wealth'),
          ('平安信托', AssetType.normal, 'wealth'),
          ('平安人寿', AssetType.normal, 'insurance'),
          ('平安产险', AssetType.normal, 'insurance'),
          ('平安车险卡', AssetType.normal, 'insurance'),
          ('平安保险卡', AssetType.normal, 'insurance'),
          ('众安财险', AssetType.normal, 'insurance'),
          ('众安保险卡', AssetType.normal, 'insurance'),
          ('招商信诺人寿', AssetType.normal, 'insurance'),
          ('招商信诺', AssetType.normal, 'insurance'),
          ('招商仁和', AssetType.normal, 'insurance'),
          ('交银康联', AssetType.normal, 'insurance'),
          ('光大永明人寿', AssetType.normal, 'insurance'),
          ('光大永明', AssetType.normal, 'insurance'),
          ('中信保诚人寿', AssetType.normal, 'insurance'),
          ('中信保诚', AssetType.normal, 'insurance'),
          ('工银安盛', AssetType.normal, 'insurance'),
          ('中银三星', AssetType.normal, 'insurance'),
          ('中信建投', AssetType.normal, 'stock'),
          ('中信建投股东卡', AssetType.normal, 'stock'),
          ('中信里昂', AssetType.normal, 'stock'),
          ('中信证券信用账户', AssetType.normal, 'stock'),
          ('招商证券信用账户', AssetType.normal, 'stock'),
          ('广发证券信用户', AssetType.normal, 'stock'),
          ('兴业证券信用账户', AssetType.normal, 'stock'),
          ('光大证券信用账户', AssetType.normal, 'stock'),
          ('平安证券信用账户', AssetType.normal, 'stock'),
          ('浙商证券信用账户', AssetType.normal, 'stock'),
          ('渤海证券信用账户', AssetType.normal, 'stock'),
          ('民生证券信用账户', AssetType.normal, 'stock'),
          ('招商证券资金卡', AssetType.normal, 'stock'),
          ('广发证券股东卡', AssetType.normal, 'stock'),
          ('汇丰晋信', AssetType.normal, 'stock'),
          ('滙豐晉信', AssetType.normal, 'stock'),
          ('工银瑞信', AssetType.normal, 'stock'),
          ('交银施罗德', AssetType.normal, 'stock'),
          ('农银汇理', AssetType.normal, 'stock'),
          ('浦银安盛', AssetType.normal, 'stock'),
          ('民生加银', AssetType.normal, 'stock'),
          ('光大保德信', AssetType.normal, 'stock'),
          ('招商期货', AssetType.normal, 'stock'),
          ('广发期货', AssetType.normal, 'stock'),
          ('上海交通大学校园卡', AssetType.normal, 'meal_card'),
          ('交通大学饭卡', AssetType.normal, 'meal_card'),
          ('北京交通大学学生卡', AssetType.normal, 'meal_card'),
          ('交通充值卡', AssetType.normal, 'stored_card'),
          ('北京公交一卡通', AssetType.normal, 'stored_card'),
          ('广州羊城通', AssetType.normal, 'stored_card'),
          ('深圳通', AssetType.normal, 'stored_card'),
          ('成都天府通', AssetType.normal, 'stored_card'),
          ('西安长安通', AssetType.normal, 'stored_card'),
          ('杭州市民卡', AssetType.normal, 'stored_card'),
          ('兴业太古汇会员卡', AssetType.normal, 'stored_card'),
          ('招商花园城会员卡', AssetType.normal, 'stored_card'),
          ('平安好车主会员卡', AssetType.normal, 'stored_card'),
          ('中石油昆仑加油卡', AssetType.normal, 'stored_card'),
          ('面包店储值卡', AssetType.normal, 'stored_card'),
          ('民生超市购物卡', AssetType.normal, 'gift_card'),
          ('星巴克星礼卡', AssetType.normal, 'gift_card'),
          ('威士忌储值卡', AssetType.normal, 'stored_card'),
          ('北京公积金', AssetType.normal, 'provident'),
          ('上海医保卡', AssetType.normal, 'medical_card'),
          ('平安医保卡', AssetType.normal, 'medical_card'),
          ('众安健康卡', AssetType.normal, 'medical_card'),
          ('员工行程垫付户', AssetType.normal, 'reimburse_acc'),
          ('安徽行程垫付户', AssetType.normal, 'reimburse_acc'),
          ('大华超市购物卡', AssetType.normal, 'gift_card'),
          ('微信先享後付', AssetType.credit, 'virtual_credit'),
          ('美團先享後付', AssetType.credit, 'virtual_credit'),
          ('平安普惠', AssetType.credit, 'credit_line'),
          ('招联金融', AssetType.credit, 'credit_line'),
          ('度小满借钱', AssetType.credit, 'credit_line'),
          ('平安養老險', AssetType.normal, 'insurance'),
          ('招商期貨', AssetType.normal, 'stock'),
          ('廣發期貨', AssetType.normal, 'stock'),
          ('中信期貨', AssetType.normal, 'stock'),
          ('中银国际', AssetType.normal, 'stock'),
          ('招银国际', AssetType.normal, 'stock'),
          ('交银国际', AssetType.normal, 'stock'),
          ('建银国际', AssetType.normal, 'stock'),
          ('国投瑞银', AssetType.normal, 'stock'),
          ('東亞前海', AssetType.normal, 'stock'),
          ('众安健康户', AssetType.normal, 'medical_card'),
          ('招商局食堂卡', AssetType.normal, 'meal_card'),
          ('浙江工商大学一卡通', AssetType.normal, 'stored_card'),
          ('中国农业大学一卡通', AssetType.normal, 'stored_card'),
          ('城市建设一卡通', AssetType.normal, 'stored_card'),
          ('兴业太古汇储值户', AssetType.normal, 'stored_card'),
          ('民生超市充值户', AssetType.normal, 'stored_card'),
          ('中信书店会员户', AssetType.normal, 'stored_card'),
          ('貴金屬賬戶', AssetType.normal, 'gold'),
          ('積存金', AssetType.normal, 'gold'),
          ('心願儲蓄', AssetType.normal, 'piggy_bank'),
          ('車輛資產', AssetType.normal, 'car_asset'),
          ('向小王借钱', AssetType.debt, 'borrow'),
          ('朋友借条', AssetType.debt, 'borrow'),
          ('應收款', AssetType.debt, 'lend'),
          ('借給小李', AssetType.debt, 'lend'),
        ];
        for (final (name, aType, expectedKey)
            in expectedPresetDisambiguations) {
          expect(
            resolveAssetVisual(name: name, assetType: aType).iconKey,
            expectedKey,
            reason: 'Disambiguation failed for "$name"',
          );
        }
      },
    );

    test(
      'BankCardVisualMeta encodes and decodes [#RRGGBB]|icon:<key> safely',
      () {
        expect(normalizeCardColorHex(null), isNull);
        expect(normalizeCardColorHex('#1565c0'), '#1565C0');
        expect(
          normalizeCardColorHex('#1565c0|icon:builtin:bank-icon.bosc'),
          '#1565C0|icon:builtin:bank-icon.bosc',
        );
        expect(
          normalizeCardColorHex('|icon:builtin:bank-icon.bosc'),
          '|icon:builtin:bank-icon.bosc',
        );

        final parsed = parseBankCardVisualMeta(
          '#E50113|icon:builtin:bank-icon.bosc',
        );
        expect(parsed.colorHex, '#E50113');
        expect(parsed.iconKey, 'builtin:bank-icon.bosc');

        // docs/modules/templates-and-cards.md R5: Preview encoding strips `|` safely without throwing!
        expect(
          encodeBankCardVisualMeta(colorHex: '#1565c0', iconKey: 'text:招|行'),
          '#1565C0|icon:text:招行',
        );
        expect(
          encodeBankCardVisualMeta(colorHex: '#1565c0', iconKey: 'text:||'),
          '#1565C0',
        );
        expect(
          tryEncodeBankCardVisualMeta(colorHex: 'not-hex', iconKey: 'text:A|B'),
          '|icon:text:AB',
        );
      },
    );
  });

  group(
    'UI flows: instant icon search, smart auto-match & manual override protection',
    () {
      testWidgets(
        'AssetEditorPage auto-matches reviewed bank SVG, searches library banks in picker, and never overwrites manual icon on rename',
        (tester) async {
          final db = AppDatabase(NativeDatabase.memory());
          final router = GoRouter(
            initialLocation: '/assets',
            routes: [
              GoRoute(path: '/assets', builder: (_, _) => const AssetsPage()),
              GoRoute(
                path: '/assets/new',
                builder: (_, _) => const AssetEditorPage(),
              ),
              GoRoute(
                path: '/assets/:id/edit',
                builder: (_, s) => AssetEditorPage(
                  assetId: int.parse(s.pathParameters['id']!),
                ),
              ),
            ],
          );

          await tester.pumpWidget(
            ProviderScope(
              retry: (_, _) => null,
              overrides: [databaseProvider.overrideWith((ref) async => db)],
              child: MaterialApp.router(routerConfig: router),
            ),
          );
          await _settle(tester);

          // 1. Create account named '招行工资卡' (and preview live changes for 众安银行, Visa信用卡, 招行Visa信用卡, 余额宝) -> auto-saves builtin:bank.cmb
          await tester.tap(find.byKey(const Key('add-asset')));
          await _settle(tester);
          // Generic default hides redundant '银行卡 · 点击更换图标或配色' subtitle
          expect(find.textContaining('点击更换'), findsNothing);
          await tester.enterText(find.byKey(const Key('asset-name')), '众安银行');
          await _settle(tester);
          expect(find.text('众安银行（已按名称自动关联）'), findsOneWidget);
          await tester.enterText(
            find.byKey(const Key('asset-name')),
            'Visa信用卡',
          );
          await _settle(tester);
          expect(find.text('Visa（已按名称自动关联）'), findsOneWidget);
          await tester.enterText(
            find.byKey(const Key('asset-name')),
            '招行Visa信用卡',
          );
          await _settle(tester);
          expect(find.text('招商银行（已按名称自动关联）'), findsOneWidget);
          await tester.enterText(find.byKey(const Key('asset-name')), '余额宝');
          await _settle(tester);
          expect(find.text('余额宝（已按名称自动关联）'), findsOneWidget);
          await tester.enterText(find.byKey(const Key('asset-name')), '招行工资卡');
          await _settle(tester);
          expect(find.text('招商银行（已按名称自动关联）'), findsOneWidget);

          await tester.enterText(
            find.byKey(const Key('asset-balance')),
            '5000',
          );
          await tester.tap(find.byKey(const Key('asset-save')));
          await _settle(tester);

          var row = await (db.select(
            db.assets,
          )..where((a) => a.name.equals('招行工资卡'))).getSingle();
          expect(row.icon, 'builtin:bank.cmb');
          expect(row.color, '#E50113');

          // 2. Edit '招行工资卡' -> rename to '工行工资卡' without touching picker -> updates to builtin:bank.icbc
          unawaited(router.push('/assets/${row.id}/edit'));
          await _settle(tester);
          expect(find.text('请在账户详情中调整余额'), findsOneWidget);
          await tester.enterText(find.byKey(const Key('asset-name')), '工行工资卡');
          await _settle(tester);
          await tester.tap(find.byKey(const Key('asset-save')));
          await _settle(tester);

          row = await (db.select(
            db.assets,
          )..where((a) => a.id.equals(row.id))).getSingle();
          expect(row.name, '工行工资卡');
          expect(row.icon, 'builtin:bank.icbc');

          // 3. Edit '工行工资卡' -> search '上海银行' in picker -> pick 'builtin:bank-icon.bosc' manually -> rename to '建行备用卡' -> manual icon preserved!
          unawaited(router.push('/assets/${row.id}/edit'));
          await _settle(tester);
          await tester.tap(
            find.byKey(const Key('asset-visual-picker-trigger')),
          );
          await _settle(tester);

          // Full-width IME search in picker ('ＢＯＳＣ') also resolves '上海银行':
          await tester.enterText(
            find.byKey(const Key('asset-picker-search-input')),
            'ＢＯＳＣ',
          );
          await _settle(tester);
          expect(
            find.byKey(const Key('visual-icon-builtin:bank-icon.bosc')),
            findsOneWidget,
          );
          await tester.enterText(
            find.byKey(const Key('asset-picker-search-input')),
            '上海银行',
          );
          await _settle(tester);
          expect(
            find.byKey(const Key('visual-icon-builtin:bank-icon.bosc')),
            findsOneWidget,
          );
          await tester.tap(
            find.byKey(const Key('visual-icon-builtin:bank-icon.bosc')),
          );
          await tester.pump();
          await tester.tap(find.byKey(const Key('visual-picker-confirm')));
          await _settle(tester);

          // Now rename to '建行备用卡' after manual pick -> must NOT overwrite 'builtin:bank-icon.bosc'
          await tester.enterText(find.byKey(const Key('asset-name')), '建行备用卡');
          await _settle(tester);
          await tester.tap(find.byKey(const Key('asset-save')));
          await _settle(tester);

          row = await (db.select(
            db.assets,
          )..where((a) => a.id.equals(row.id))).getSingle();
          expect(row.name, '建行备用卡');
          expect(row.icon, 'builtin:bank-icon.bosc');
          expect(row.color, '#0F469B');

          // Re-open edit on '建行备用卡' and rename again to '农行日常卡' -> saved manual icon STILL preserved
          // and subtitle shows manual icon label ('上海银行') without false '（已按名称自动关联）'!
          unawaited(router.push('/assets/${row.id}/edit'));
          await _settle(tester);
          expect(find.text('上海银行'), findsOneWidget);
          expect(find.textContaining('已按名称自动关联'), findsNothing);
          await tester.enterText(find.byKey(const Key('asset-name')), '农行日常卡');
          await _settle(tester);
          await tester.tap(find.byKey(const Key('asset-save')));
          await _settle(tester);

          row = await (db.select(
            db.assets,
          )..where((a) => a.id.equals(row.id))).getSingle();
          expect(row.name, '农行日常卡');
          expect(row.icon, 'builtin:bank-icon.bosc');

          await _disposeApp(tester);
          router.dispose();
          await db.close();
        },
      );

      testWidgets(
        'BankCardsPage & BankCardEditorPage auto-match bank SVG logo and preserve manual icon override across edits',
        (tester) async {
          final db = AppDatabase(NativeDatabase.memory());
          await tester.pumpWidget(
            ProviderScope(
              retry: (_, _) => null,
              overrides: [databaseProvider.overrideWith((ref) async => db)],
              child: const MaterialApp(home: BankCardsPage()),
            ),
          );
          await _settle(tester);

          // Add '招商银行储蓄卡' -> live auto-matches builtin:bank.cmb while keeping card_color null
          await tester.tap(find.byKey(const Key('add_bank_card_fab')));
          await _settle(tester);
          // Unmatched empty card hides generic subtitle and removes Luhn badge / duplicate color card
          expect(find.textContaining('点击更换'), findsNothing);
          expect(find.textContaining('Luhn'), findsNothing);
          expect(find.byKey(const Key('editor_luhn_badge')), findsNothing);
          expect(find.byKey(const Key('card_color_default')), findsNothing);

          await tester.enterText(
            find.byKey(const Key('bank_card_name_input')),
            '招商银行储蓄卡',
          );
          await _settle(tester);
          expect(find.text('招商银行（已按名称自动关联）'), findsOneWidget);

          await tester.enterText(
            find.byKey(const Key('bank_card_no_input')),
            '6225 8810 1234 5678',
          );
          await tester.tap(find.byKey(const Key('save_bank_card_button')));
          await _settle(tester);

          var savedCard = await (db.select(db.bankCards)).getSingle();
          expect(savedCard.cardColor, isNull);
          expect(find.byType(BankCardIconAvatar), findsOneWidget);
          expect(find.textContaining('Luhn'), findsNothing);

          // Edit card -> manually pick 'builtin:bank-icon.bosc' + '#1677FF' in visual picker -> rename to '工行工资卡' -> manual icon preserved!
          await tester.tap(find.byKey(Key('edit_bank_card_${savedCard.id}')));
          await _settle(tester);
          await tester.tap(
            find.byKey(const Key('bank_card_icon_picker_trigger')),
          );
          await _settle(tester);
          await tester.tap(find.byKey(const Key('visual-color-#1677FF')));
          await tester.pump();
          await tester.enterText(
            find.byKey(const Key('asset-picker-search-input')),
            '上海银行',
          );
          await _settle(tester);
          await tester.tap(
            find.byKey(const Key('visual-icon-builtin:bank-icon.bosc')),
          );
          await tester.pump();
          await tester.tap(find.byKey(const Key('visual-picker-confirm')));
          await _settle(tester);

          expect(find.text('上海银行'), findsOneWidget);
          expect(find.textContaining('手动指定'), findsNothing);
          await tester.enterText(
            find.byKey(const Key('bank_card_name_input')),
            '工行工资卡',
          );
          await _settle(tester);
          // Manual override must NOT be overwritten by typing '工行工资卡'!
          expect(find.text('上海银行'), findsOneWidget);
          expect(find.textContaining('中国工商银行'), findsNothing);

          await tester.tap(find.byKey(const Key('save_bank_card_button')));
          await _settle(tester);

          savedCard = await (db.select(db.bankCards)).getSingle();
          expect(savedCard.cardColor, '#1677FF|icon:builtin:bank-icon.bosc');

          // Edit again -> tap '自动匹配' chip -> resets back to pure '#1677FF' & ICBC auto-match!
          await tester.tap(find.byKey(Key('edit_bank_card_${savedCard.id}')));
          await _settle(tester);
          await tester.tap(
            find.byKey(const Key('bank_card_icon_picker_trigger')),
          );
          await _settle(tester);
          await tester.tap(
            find.byKey(const Key('bank-card-picker-reset-auto')),
          );
          await _settle(tester);
          expect(find.text('中国工商银行（已按名称自动关联）'), findsOneWidget);
          await tester.tap(find.byKey(const Key('save_bank_card_button')));
          await _settle(tester);

          savedCard = await (db.select(db.bankCards)).getSingle();
          expect(savedCard.cardColor, '#1677FF');

          await _disposeApp(tester);
          await db.close();
        },
      );

      test(
        'CsvExcelService auto-created funding & credit accounts associate calibrated regional bank and e-CNY icons with trailing card digits',
        () async {
          final db = AppDatabase(NativeDatabase.memory());
          addTearDown(db.close);
          final csvService = CsvExcelService(db);

          final csvBytes = encodeCsvBytes(const [
            csvExportHeader15,
            [
              '2026-03-15 12:00',
              '支出',
              '日常账本',
              '餐饮',
              '',
              '45.00',
              'CNY',
              '上海银行储蓄卡(8899)',
              '',
              '午餐',
              '',
              '',
              '',
              '否',
              '否',
            ],
            [
              '2026-03-15 18:30',
              '支出',
              '日常账本',
              '购物',
              '',
              '199.00',
              'CNY',
              '宁波银行信用卡(1234)',
              '',
              '日用品',
              '',
              '',
              '',
              '否',
              '否',
            ],
            [
              '2026-03-16 09:00',
              '收入',
              '日常账本',
              '工资',
              '',
              '8000.00',
              'CNY',
              '沪农商工资卡（6688）',
              '',
              '月薪',
              '',
              '',
              '',
              '否',
              '否',
            ],
            [
              '2026-03-16 10:00',
              '支出',
              '日常账本',
              '交通',
              '',
              '4.00',
              'CNY',
              '工行数字人民币(0012)',
              '',
              '地铁',
              '',
              '',
              '',
              '否',
              '否',
            ],
            [
              '2026-03-16 11:00',
              '支出',
              '日常账本',
              '餐饮',
              '',
              '38.00',
              'CNY',
              '恆生銀行貸記卡(7788)',
              '',
              '早茶',
              '',
              '',
              '',
              '否',
              '否',
            ],
          ]);

          final preview = await csvService.previewImport(
            bytes: csvBytes,
            fileName: 'regional_banks.csv',
            targetBookId: defaultBookId,
          );
          expect(preview.failRows, isEmpty);
          final result = await csvService.commitImport(
            commandId: 'csv-regional-bank-icons',
            preview: preview,
            selectedBookId: defaultBookId,
            autoCreateMissingAccounts: true,
          );
          expect(result.createdAccountCount, 5);

          final created = await db.select(db.assets).get();
          final bosc = created.singleWhere((a) => a.name == '上海银行储蓄卡(8899)');
          expect(bosc.type, AssetType.normal);
          expect(bosc.icon, 'builtin:bank-icon.bosc');
          expect(bosc.color, '#0F469B');

          final nbcb = created.singleWhere((a) => a.name == '宁波银行信用卡(1234)');
          expect(nbcb.type, AssetType.credit);
          expect(nbcb.icon, 'builtin:bank-icon.nbcb');
          expect(nbcb.color, '#F2933B');

          final srcb = created.singleWhere((a) => a.name == '沪农商工资卡（6688）');
          expect(srcb.type, AssetType.normal);
          expect(srcb.icon, 'builtin:bank-icon.srcb');
          expect(srcb.color, '#00469B');

          final ecny = created.singleWhere((a) => a.name == '工行数字人民币(0012)');
          expect(ecny.type, AssetType.normal);
          expect(ecny.icon, 'builtin:pay.ecny');
          expect(ecny.color, '#275FF5');

          final hangseng = created.singleWhere(
            (a) => a.name == '恆生銀行貸記卡(7788)',
          );
          expect(hangseng.type, AssetType.credit);
          expect(hangseng.icon, 'builtin:bank-icon.hangseng');
          expect(hangseng.color, '#FE0009');
        },
      );
    },
  );
}
