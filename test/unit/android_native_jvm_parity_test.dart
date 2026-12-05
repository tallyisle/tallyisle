import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tallyisle/domain/rules/auto_map_rules.dart';

File? _findFirstMatchingFile(Directory root, bool Function(String name) match) {
  if (!root.existsSync()) return null;
  try {
    for (final entity in root.listSync(recursive: true, followLinks: false)) {
      if (entity is File && match(p.basename(entity.path))) {
        return entity;
      }
    }
  } on FileSystemException {
    return null;
  }
  return null;
}

String? _resolveJavaExecutable() {
  final javaHome = Platform.environment['JAVA_HOME'];
  if (javaHome != null && javaHome.isNotEmpty) {
    final binName = Platform.isWindows ? 'java.exe' : 'java';
    final candidate = File(p.join(javaHome, 'bin', binName));
    if (candidate.existsSync()) return candidate.path;
  }
  for (final dir in const [
    '../toolchain/jdk-17/bin',
    '/usr/lib/jvm/java-17-openjdk-amd64/bin',
    '/usr/lib/jvm/java-17-openjdk-arm64/bin',
  ]) {
    final candidate = File(
      p.join(dir, Platform.isWindows ? 'java.exe' : 'java'),
    );
    if (candidate.existsSync()) return candidate.path;
  }
  return null;
}

(File compilerJar, File stdlibJar, File androidJar)? _resolveJvmToolchain() {
  final gradleRoots = <Directory>[
    if (Platform.environment['GRADLE_USER_HOME'] case final gh?
        when gh.isNotEmpty)
      Directory(gh),
    Directory('../toolchain/gradle'),
  ];
  File? compilerJar;
  File? stdlibJar;
  for (final root in gradleRoots) {
    compilerJar ??= _findFirstMatchingFile(
      root,
      (n) =>
          n.startsWith('kotlin-compiler-embeddable-2.') && n.endsWith('.jar'),
    );
    stdlibJar ??= _findFirstMatchingFile(
      root,
      (n) => RegExp(r'^kotlin-stdlib-2\.\d+\.\d+\.jar$').hasMatch(n),
    );
    if (compilerJar != null && stdlibJar != null) break;
  }

  final androidRoots = <Directory>[
    if (Platform.environment['ANDROID_HOME'] case final ah? when ah.isNotEmpty)
      Directory(p.join(ah, 'platforms')),
    if (Platform.environment['ANDROID_SDK_ROOT'] case final sr?
        when sr.isNotEmpty)
      Directory(p.join(sr, 'platforms')),
    Directory('../toolchain/android-sdk/platforms'),
  ];
  File? androidJar;
  for (final root in androidRoots) {
    androidJar ??= _findFirstMatchingFile(root, (n) => n == 'android.jar');
    if (androidJar != null) break;
  }

  if (compilerJar == null || stdlibJar == null || androidJar == null) {
    return null;
  }
  return (compilerJar, stdlibJar, androidJar);
}

void main() {
  test(
    'Android JVM bytecode verification: AutoBillNativeInbox & AutoBillAccessibilityService parity on ReDoS, 1:1 dialect, fullwidth digits, 10s detail enrichment & reverse persistence',
    () async {
      const parityMatrix = <(String, bool)>[
        // Safe patterns (must be TRUE in both Dart & Kotlin)
        (
          r'账户(?<account>\d{4})于(?<time>\d{1,2}月\d{1,2}日\d{1,2}:\d{2})在(?<merchant>[^，,。]+)(?:消费|支出)(?:人民币)?(?<amount>\d+(?:\.\d{1,2})?)元',
          true,
        ),
        (
          r'(?:商户|档口)[：:\s]*(?<merchant>[^\n，,]+)[\s\S]{0,60}?(?:消费金额|订单金额)[：:\s]*[¥￥]?(?<amount>\d+(?:\.\d{1,2})?)(?:[\s\S]{0,40}?(?:餐补优惠|补贴|优惠)[：:\s]*[¥￥]?(?<discount>\d+(?:\.\d{1,2})?))?',
          true,
        ),
        (
          r'尾号(?<account>\d{4})向(?<toAccount>[^\n，,0-9]*\d{4}|余额宝|零钱通)转出(?<amount>\d+(?:\.\d{1,2})?)元',
          true,
        ),
        (r'消费(?<amount>(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)元', true),
        (r'\[(?<merchant>[^\]]+)](?<amount>\d+\.\d{2})', true),
        (r'商户：\s*(?<merchant>.+?)\s+金额：(?<amount>\d+\.\d{2})', true),
        (r'\u00A5(?<amount>\d+\.\d{2})', true),
        (r'\x24(?<amount>\d+\.\d{2})', true),
        (r'消费(?<amount>(?:\d{3})+)', true),
        (r'消费(?<amount>(?:[,\s]\d{3})+)', true),
        (r'(?<a1>\d+)(?:元)(?<a2>\d+)', true),
        // Evil ReDoS & cross-engine divergent patterns (must be FALSE in both Dart & Kotlin)
        (r'消费\s*(?<amount>(a+)+)$', false),
        (r'消费\s*(?<amount>(?:aa?)+)$', false),
        (r'(?<amount>(?:\d\d?)+)$', false),
        (r'(?<amount>(?:a{0,1}a)+)$', false),
        (r'(?<amount>(?:a{1,2})+)$', false),
        (r'(?<amount>((?:aa?))+)$', false),
        (r'(?<amount>(?:a|)+)$', false),
        (r'(?<amount>((?:a|aa))+)$', false),
        (r'(?<amount>(?:\x61|aa)+)$', false),
        (r'(?<amount>(?:\u0061|aa)+)$', false),
        (r'(?<amount>(?:\:|::)+)$', false),
        (r'消费\s*(?<amount>\d+\d+)$', false),
        (r'消费\s*(?<amount>a+a+)$', false),
        (r'(?<a1>\d+)(?<a2>\d+)$', false),
        (r'消费(?<amount>\d+\w+[0-9]+\S+)$', false),
        (r'商户(?<merchant>[a--z]+)(?<amount>\d+)', false),
        (r'商户(?<merchant>[a~~z]+)(?<amount>\d+)', false),
        (r'(?<tag>\w+)消费(?<amount>\d+)\1', false),
        (r'(?<tag>\w+)消费(?<amount>\d+)\k<tag>', false),
        (r'(?<=消费\s+)(?<amount>\d+\.\d{2})', false),
        (r'.*a.*b.*c.*d.*(?<amount>\d+)', false),
        (r'.*.*(?<amount>\d+)', false),
        (r'.* .*(?<amount>\d+)', false),
        (r'[\s\S]*[\s\S]*(?<amount>\d+)', false),
        (r'(?<pay_amount>\d+\.\d{2})', false),
        (r'(?<金额>\d+\.\d{2})', false),
        (r'消费{(?<amount>\d+\.\d{2})}', false),
        (r'消费(?<amount>\d+\.\d{2})}', false),
        (r'商户(?<merchant>[^]+)金额(?<amount>\d+)', false),
        (r'\[(?<merchant>[^]]+)\](?<amount>\d+)', false),
        (r'商户(?<merchant>[a-z&&[^m]]+)(?<amount>\d+)', false),
        (r'(?i)usd\s*(?<amount>\d+\.\d{2})', false),
        (r'\A消费(?<amount>\d+\.\d{2})', false),
        (r'消费(?<amount>\d+\.\d{2})\Z', false),
        (r'消费(?<amount>\d+\.\d{2})\z', false),
        (r'\G消费(?<amount>\d+\.\d{2})', false),
        (r'\Q消费\E(?<amount>\d+\.\d{2})', false),
        (r'\p{Sc}(?<amount>\d+\.\d{2})', false),
        (r'消费\x1(?<amount>\d+\.\d{2})', false),
        (r'消费\u123(?<amount>\d+\.\d{2})', false),
        (r'商户(?<merchant>[\b]+)(?<amount>\d+)', false),
      ];

      // 1. Verify Dart side on all matrix entries first:
      for (final (pattern, expectedSafe) in parityMatrix) {
        final dartSafe = inspectCustomRegexSafetyAndDialect(pattern) == null;
        expect(
          dartSafe,
          expectedSafe,
          reason: 'Dart safety mismatch for pattern: $pattern',
        );
      }

      // 2. Locate local offline JDK + Kotlin compiler + Android SDK stub jar:
      final javaBin = _resolveJavaExecutable();
      final toolchain = _resolveJvmToolchain();
      if (javaBin == null || toolchain == null) {
        // Non-Android desktop CI runners without Android SDK skip bytecode execution cleanly.
        return;
      }
      final (compilerJar, stdlibJar, androidJar) = toolchain;

      final tmpDir = await Directory.systemTemp.createTemp('ti_jvm_parity_');
      addTearDown(() async {
        if (tmpDir.existsSync()) {
          await tmpDir.delete(recursive: true);
        }
      });

      final classesDir = Directory(p.join(tmpDir.path, 'classes'))
        ..createSync(recursive: true);
      final stubKt = File(p.join(tmpDir.path, 'StubsAndRunner.kt'));

      final matrixKotlinLines = StringBuffer();
      for (final (pattern, expectedSafe) in parityMatrix) {
        final escaped = pattern.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
        matrixKotlinLines.writeln('        Pair("$escaped", $expectedSafe),');
      }

      await stubKt.writeAsString('''
package com.tallyisle.app

import android.content.Context

object AutoBillPromptNotifier {
    fun cancelCaptureNotification(context: Context, captureId: String) {}
    fun postCaptureFallback(context: Context, event: CapturedPaymentEvent) {}
}

object JvmNativeParityRunner {
    private fun checkEq(label: String, actual: Any?, expected: Any?) {
        if (actual != expected) {
            throw AssertionError("\$label: expected <\$expected> but got <\$actual>")
        }
    }

    @JvmStatic
    fun main(args: Array<String>) {
        val matrix = listOf(
$matrixKotlinLines        )
        for ((pattern, expectedSafe) in matrix) {
            val actualSafe = AutoBillNativeInbox.isSafeCustomRegexPattern(pattern)
            checkEq("isSafeCustomRegexPattern(\$pattern)", actualSafe, expectedSafe)
        }

        // Unescaped closing `]` outside `[...]` compiles & extracts in Kotlin ICU Pattern
        val bracketRules = AutoBillNativeInbox.normalizeCustomRegexRules(
            listOf(
                mapOf(
                    "id" to "b1",
                    "name" to "方括号商户",
                    "enabled" to true,
                    "pattern" to """\\[(?<merchant>[^\\]]+)](?<amount>\\d+\\.\\d{2})""",
                    "fixedRecordType" to "expense",
                ),
            ),
        )
        checkEq("bracketRules.size", bracketRules.size, 1)
        val bracketHit = AutoBillNativeInbox.matchCustomRegexRules(
            "[瑞幸咖啡]18.50",
            "com.company.canteen",
            bracketRules,
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        checkEq("bracketHit.merchant", bracketHit?.merchant, "瑞幸咖啡")
        checkEq("bracketHit.amount", bracketHit?.amountFormatted, "18.50")

        // Fullwidth digits `消费１５.００元` match both `\\d+` and `[0-9]+` identically
        for (pat in listOf("""消费(?<amount>\\d+\\.\\d{2})元""", """消费(?<amount>[0-9]+\\.[0-9]{2})元""")) {
            val fwRules = AutoBillNativeInbox.normalizeCustomRegexRules(
                listOf(mapOf("id" to "fw", "name" to "全角测试", "pattern" to pat)),
            )
            val fwHit = AutoBillNativeInbox.matchCustomRegexRules(
                "餐卡通知：消费１５.００元",
                "com.company.canteen",
                fwRules,
                AutoBillNativeInbox.STRICTNESS_STRICT,
            )
            checkEq("fullwidthHit(\$pat)", fwHit?.amountFormatted, "15.00")
        }

        // P0-4: Accessibility split nodes preserve repeated decimal digits (18.18) and duplicate merchant value
        val splitDigits = ArrayList<String>()
        for (tok in listOf("支付成功", "¥", "18", ".", "18")) {
            AutoBillAccessibilityService.appendCollectedNodeText(splitDigits, tok)
        }
        val mergedDigits = AutoBillAccessibilityService.mergeSplitAccessibilityNodes(splitDigits)
        checkEq("mergedDigits contains ¥18.18", mergedDigits.contains("¥18.18"), true)

        val detailNodes = ArrayList<String>()
        for (tok in listOf("账单详情", "瑞幸咖啡", "-18.50", "当前状态", "支付成功", "商户全称", "瑞幸咖啡", "收单机构", "财付通")) {
            AutoBillAccessibilityService.appendCollectedNodeText(detailNodes, tok)
        }
        val mergedDetail = AutoBillAccessibilityService.mergeSplitAccessibilityNodes(detailNodes)
        checkEq("mergedDetail preserves 商户全称：瑞幸咖啡", mergedDetail.contains("商户全称：瑞幸咖啡"), true)
        checkEq("mergedDetail never corrupts to 商户全称：收单机构", mergedDetail.contains("商户全称：收单机构"), false)

        // P1-2 (Forward): Bare WeChat notification at t=1000ms -> 10s later WeChat 账单详情 with 原价18+优惠3+实付15+瑞幸+招行8821
        AutoBillNativeInbox.clearRecentFingerprintsForTesting()
        val dNotif = AutoBillNativeInbox.checkDuplicateOrSupersede(
            CapturedPaymentEvent(
                packageName = "com.tencent.mm",
                rawText = "微信支付\\n-¥15.00",
                capturedAtMs = 1_000L,
                channel = AutoBillNativeInbox.CHANNEL_NOTIFICATION,
                captureId = "cap_wx_bare",
            ),
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        checkEq("bare notif not dropped", dNotif.dropEvent, false)
        checkEq("bare notif not suppressed", dNotif.suppressNotification, false)

        val detailText = "账单详情\\n当前状态：支付成功\\n商户全称：瑞幸咖啡\\n商品金额：¥18.00\\n优惠：¥3.00\\n支付金额：¥15.00\\n支付方式：招商银行信用卡(8821)\\n支付时间：2026-12-05 10:00:10\\n交易单号：420099"
        val dDetail1 = AutoBillNativeInbox.checkDuplicateOrSupersede(
            CapturedPaymentEvent(
                packageName = "com.tencent.mm",
                rawText = detailText,
                capturedAtMs = 11_000L,
                channel = AutoBillNativeInbox.CHANNEL_ACCESSIBILITY,
                captureId = "cap_wx_detail_1",
            ),
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        checkEq("10s detail page NOT dropped", dDetail1.dropEvent, false)
        checkEq("10s detail page suppresses 2nd notification", dDetail1.suppressNotification, true)

        // Scrolling same detail page 500ms later with slightly different footer line brings no new clues -> dropped!
        val dDetailScroll = AutoBillNativeInbox.checkDuplicateOrSupersede(
            CapturedPaymentEvent(
                packageName = "com.tencent.mm",
                rawText = "\$detailText\\n账单服务：常见问题",
                capturedAtMs = 11_500L,
                channel = AutoBillNativeInbox.CHANNEL_ACCESSIBILITY,
                captureId = "cap_wx_detail_scroll",
            ),
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        checkEq("detail scroll spam dropped", dDetailScroll.dropEvent, true)

        // P1-2 (Reverse cold-background): Rich accessibility checkout/detail first -> bare notification 2s later
        // Must NEVER set removeOldPersisted = true!
        AutoBillNativeInbox.clearRecentFingerprintsForTesting()
        val dRichA11yFirst = AutoBillNativeInbox.checkDuplicateOrSupersede(
            CapturedPaymentEvent(
                packageName = "com.tencent.mm",
                rawText = detailText,
                capturedAtMs = 30_000L,
                channel = AutoBillNativeInbox.CHANNEL_ACCESSIBILITY,
                captureId = "cap_a11y_rich_first",
            ),
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        checkEq("rich a11y first accepted", dRichA11yFirst.dropEvent, false)

        val dBareNotifSecond = AutoBillNativeInbox.checkDuplicateOrSupersede(
            CapturedPaymentEvent(
                packageName = "com.tencent.mm",
                rawText = "微信支付\\n-¥15.00",
                capturedAtMs = 32_000L,
                channel = AutoBillNativeInbox.CHANNEL_NOTIFICATION,
                captureId = "cap_notif_bare_second",
            ),
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        checkEq("bare notif after rich a11y never deletes persisted a11y", dBareNotifSecond.removeOldPersisted, false)
        checkEq("bare notif after rich a11y dropped to keep rich alert", dBareNotifSecond.dropEvent, true)

        // P1-2 (Reverse item-only a11y -> store notification): keeps both persisted (`removeOldPersisted = false`)!
        AutoBillNativeInbox.clearRecentFingerprintsForTesting()
        AutoBillNativeInbox.checkDuplicateOrSupersede(
            CapturedPaymentEvent(
                packageName = "com.tencent.mm",
                rawText = "账单详情\\n当前状态：支付成功\\n商品说明：伯牙绝弦\\n商品金额：¥25.00\\n优惠：¥3.00\\n支付金额：¥22.00\\n交易单号：420888",
                capturedAtMs = 50_000L,
                channel = AutoBillNativeInbox.CHANNEL_ACCESSIBILITY,
                captureId = "cap_a11y_item",
            ),
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        val dStoreNotif = AutoBillNativeInbox.checkDuplicateOrSupersede(
            CapturedPaymentEvent(
                packageName = "com.tencent.mm",
                rawText = "微信支付\\n霸王茶姬\\n-¥22.00",
                capturedAtMs = 52_000L,
                channel = AutoBillNativeInbox.CHANNEL_NOTIFICATION,
                captureId = "cap_notif_store",
            ),
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        checkEq("store notif after item-only a11y not dropped", dStoreNotif.dropEvent, false)
        checkEq("store notif after item-only a11y keeps persisted a11y", dStoreNotif.removeOldPersisted, false)
        checkEq("store notif cancels old a11y notification", dStoreNotif.cancelCaptureId, "cap_a11y_item")

        // P1-2 Net vs Gross non-collision within 15s:
        // First bill: undiscounted ¥15.00; 8s later: DIFFERENT bill with gross ¥15.00, discount ¥3.00, net ¥12.00!
        AutoBillNativeInbox.clearRecentFingerprintsForTesting()
        AutoBillNativeInbox.checkDuplicateOrSupersede(
            CapturedPaymentEvent(
                packageName = "com.tencent.mm",
                rawText = "微信支付\\n瑞幸咖啡\\n-¥15.00",
                capturedAtMs = 70_000L,
                channel = AutoBillNativeInbox.CHANNEL_NOTIFICATION,
                captureId = "cap_bill1_15",
            ),
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        val dBill2Net12 = AutoBillNativeInbox.checkDuplicateOrSupersede(
            CapturedPaymentEvent(
                packageName = "com.tencent.mm",
                rawText = "账单详情\\n当前状态：支付成功\\n商户全称：瑞幸咖啡\\n商品金额：¥15.00\\n优惠：¥3.00\\n支付金额：¥12.00\\n交易单号：420999",
                capturedAtMs = 78_000L,
                channel = AutoBillNativeInbox.CHANNEL_ACCESSIBILITY,
                captureId = "cap_bill2_net12",
            ),
            AutoBillNativeInbox.STRICTNESS_STRICT,
        )
        checkEq("distinct net ¥12 bill (gross ¥15) NOT dropped", dBill2Net12.dropEvent, false)
        checkEq("distinct net ¥12 bill NOT suppressed", dBill2Net12.suppressNotification, false)
        checkEq("distinct net ¥12 bill cancels nothing", dBill2Net12.cancelCaptureId, null)

        // Multi-discount detail page reconciliation (商品金额 18.00 / 优惠 2.00 / 立减金抵扣 1.00 / 支付金额 15.00):
        val multiDiscAmounts = AutoBillNativeInbox.extractStructuredAmounts(
            "账单详情\\n商品金额：¥18.00\\n优惠：¥2.00\\n立减金抵扣：¥1.00\\n支付金额：¥15.00",
        )
        checkEq("multiDiscAmounts.grossFormatted", multiDiscAmounts.grossFormatted, "18.00")
        checkEq("multiDiscAmounts.netFormatted", multiDiscAmounts.netFormatted, "15.00")
        checkEq("multiDiscAmounts.discountFormatted", multiDiscAmounts.discountFormatted, "3.00")

        println("ALL_JVM_ASSERTIONS_PASSED")
    }
}
''');

      final sep = Platform.isWindows ? ';' : ':';
      final compilerVmCp = [
        compilerJar.path,
        stdlibJar.path,
        p.join(compilerJar.parent.path, '*'),
      ].join(sep);
      final compileCp = [stdlibJar.path, androidJar.path].join(sep);
      final compileRes = await Process.run(javaBin, <String>[
        '-cp',
        compilerVmCp,
        'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
        '-no-stdlib',
        '-jvm-target',
        '17',
        '-Werror',
        '-classpath',
        compileCp,
        '-d',
        classesDir.path,
        'android/app/src/main/kotlin/com/tallyisle/app/AutoBillNativeInbox.kt',
        'android/app/src/main/kotlin/com/tallyisle/app/AutoBillAccessibilityService.kt',
        stubKt.path,
      ]);
      expect(
        compileRes.exitCode,
        0,
        reason:
            'kotlinc -Werror failed:\nstdout:\n${compileRes.stdout}\nstderr:\n${compileRes.stderr}',
      );

      final runCp = [
        classesDir.path,
        stdlibJar.path,
        androidJar.path,
      ].join(sep);
      final runRes = await Process.run(javaBin, <String>[
        '-cp',
        runCp,
        'com.tallyisle.app.JvmNativeParityRunner',
      ]);
      expect(
        runRes.exitCode,
        0,
        reason:
            'JVM runner failed:\nstdout:\n${runRes.stdout}\nstderr:\n${runRes.stderr}',
      );
      expect('${runRes.stdout}', contains('ALL_JVM_ASSERTIONS_PASSED'));
    },
  );
}
