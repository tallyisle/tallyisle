package com.tallyisle.app

import android.accessibilityservice.AccessibilityService
import android.content.ComponentName
import android.content.Context
import android.provider.Settings
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * Local-only Android AccessibilityService for capturing payment confirmation / notification
 * texts from supported payment, bank & SMS apps and queueing them for draft review (`F-020`).
 *
 * Optional enhancement channel (`channel = "accessibility"`) next to
 * [AutoBillNotificationListenerService]; both feed the shared [AutoBillNativeInbox] which
 * applies the business switch and cross-channel 15 second de-duplication.
 *
 * Never uploads screen data anywhere; all parsing and confirmation happen locally in TallyIsle.
 */
class AutoBillAccessibilityService : AccessibilityService() {
    override fun onServiceConnected() {
        super.onServiceConnected()
        activeInstance = this
        applyMonitoredPackages(AutoBillNativeInbox.loadConfig(applicationContext).monitoredPackages)
    }

    override fun onDestroy() {
        if (activeInstance === this) {
            activeInstance = null
        }
        super.onDestroy()
    }

    private fun applyMonitoredPackages(packages: Set<String>) {
        try {
            val info = serviceInfo ?: return
            info.packageNames = if (packages.isEmpty()) {
                arrayOf(packageName)
            } else {
                packages.toTypedArray()
            }
            serviceInfo = info
        } catch (_: Exception) {
            // Keep static XML package filter if runtime update is rejected on OEM ROM.
        }
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        val pkg = event.packageName?.toString()?.trim().orEmpty()
        if (pkg.isEmpty() || pkg !in SUPPORTED_PACKAGES) return
        val config = AutoBillNativeInbox.loadConfig(applicationContext)
        if (!config.enableAccessibilityCapture || pkg !in config.monitoredPackages) return

        val collected = LinkedHashSet<String>()
        for (seq in event.text) {
            val s = seq?.toString()?.trim().orEmpty()
            if (s.isNotEmpty()) {
                collected.add(s)
            }
        }
        val contentDesc = event.contentDescription?.toString()?.trim().orEmpty()
        if (contentDesc.isNotEmpty()) {
            collected.add(contentDesc)
        }

        val root = rootInActiveWindow
        if (root != null && root.packageName?.toString() == pkg) {
            collectNodeTexts(root, collected, depth = 0)
        }

        if (collected.isEmpty()) return
        val mergedLines = mergeSplitAccessibilityNodes(collected)
        val joined = mergedLines.joinToString("\n")
        if (!CASHIER_COMPLETION_REGEX.containsMatchIn(joined)) return
        if (!AutoBillNativeInbox.looksLikePaymentText(
                joined,
                config.captureStrictness,
                config.excludedKeywords,
                pkg,
            )
        ) {
            return
        }

        AutoBillNativeInbox.ingestCaptured(
            applicationContext,
            CapturedPaymentEvent(
                packageName = pkg,
                rawText = joined,
                capturedAtMs = System.currentTimeMillis(),
                channel = AutoBillNativeInbox.CHANNEL_ACCESSIBILITY,
            ),
        )
    }

    override fun onInterrupt() {
        // No active feedback resources to release.
    }

    private fun collectNodeTexts(
        node: AccessibilityNodeInfo,
        out: MutableSet<String>,
        depth: Int,
    ) {
        if (depth > MAX_TREE_DEPTH || out.size >= MAX_COLLECTED_LINES) return
        val nodeText = node.text?.toString()?.trim().orEmpty()
        if (nodeText.isNotEmpty() && nodeText.length <= MAX_SINGLE_LINE_CHARS) {
            out.add(nodeText)
        }
        val desc = node.contentDescription?.toString()?.trim().orEmpty()
        if (desc.isNotEmpty() && desc.length <= MAX_SINGLE_LINE_CHARS) {
            out.add(desc)
        }
        val count = node.childCount
        for (i in 0 until count) {
            if (out.size >= MAX_COLLECTED_LINES) break
            val child = node.getChild(i) ?: continue
            collectNodeTexts(child, out, depth + 1)
        }
    }

    companion object {
        private const val MAX_COLLECTED_LINES = 80
        private const val MAX_TREE_DEPTH = 14
        private const val MAX_SINGLE_LINE_CHARS = 200

        @Volatile
        private var activeInstance: AutoBillAccessibilityService? = null

        private val STANDALONE_SIGN_OR_CURRENCY_REGEX = Regex(
            """^(?:[+-]|[¥￥$€£]|HK\$|US\$|CNY|RMB|USD|EUR|GBP|HKD|JPY|[+-]\s*(?:[¥￥$€£]|HK\$|US\$)|人民币)$""",
            RegexOption.IGNORE_CASE,
        )
        private val PURE_DIGITS_AMOUNT_REGEX = Regex(
            """^(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?$""",
        )
        private val FRACTION_TAIL_REGEX = Regex("""^\.\d{1,2}\s*元?$""")
        private val PURE_TWO_FRACTION_DIGITS_REGEX = Regex("""^\d{1,2}\s*元?$""")
        private val STANDALONE_TRAILING_UNIT_REGEX = Regex(
            """^(?:元|圆|美元|港币|港元|欧元|英镑|日元)$""",
        )

        /**
         * Rejoins split cashier amount views (e.g. `["-"] + ["¥"] + ["18"] + [".50"]` -> `"-¥18.50"`,
         * `["支付成功", "18.50", "元"]` -> `["支付成功", "18.50元"]`) before passing the window text to
         * the 4-layer payment parser (`F-08`).
         */
        internal fun mergeSplitAccessibilityNodes(rawLines: Collection<String>): List<String> {
            val items = rawLines.map { it.trim() }.filter { it.isNotEmpty() }
            if (items.size <= 1) return items
            val out = ArrayList<String>(items.size)
            var i = 0
            while (i < items.size) {
                var cur = items[i]
                if (STANDALONE_SIGN_OR_CURRENCY_REGEX.matches(cur) && i + 1 < items.size) {
                    val next = items[i + 1]
                    if (STANDALONE_SIGN_OR_CURRENCY_REGEX.matches(next) && i + 2 < items.size &&
                        PURE_DIGITS_AMOUNT_REGEX.matches(items[i + 2])
                    ) {
                        cur = "$cur$next${items[i + 2]}"
                        i += 2
                    } else if (PURE_DIGITS_AMOUNT_REGEX.matches(next)) {
                        cur = "$cur$next"
                        i += 1
                    }
                }
                if (Regex("""\d$""").containsMatchIn(cur) && !cur.contains('.')) {
                    if (i + 1 < items.size && FRACTION_TAIL_REGEX.matches(items[i + 1])) {
                        cur = "$cur${items[i + 1]}"
                        i += 1
                    } else if (i + 2 < items.size &&
                        items[i + 1] == "." &&
                        PURE_TWO_FRACTION_DIGITS_REGEX.matches(items[i + 2])
                    ) {
                        cur = "$cur.${items[i + 2]}"
                        i += 2
                    }
                }
                if (i + 1 < items.size &&
                    STANDALONE_TRAILING_UNIT_REGEX.matches(items[i + 1]) &&
                    Regex("""\d$""").containsMatchIn(cur)
                ) {
                    cur = "$cur${items[i + 1]}"
                    i += 1
                }
                out.add(cur)
                i += 1
            }
            return out
        }

        fun syncActivePackageFilter(context: Context) {
            val svc = activeInstance ?: return
            val cfg = AutoBillNativeInbox.loadConfig(context.applicationContext)
            svc.applyMonitoredPackages(cfg.monitoredPackages)
        }

        /** Explicit cashier completion anchor required before scraping an accessibility window. */
        internal val CASHIER_COMPLETION_REGEX = Regex(
            """支付成功|付款成功|成功付款|交易成功|收款成功|成功收款|转账成功|还款成功|提现成功|充值成功""",
        )

        /** Payment apps + major bank apps + SMS apps (identical to the notification channel). */
        val SUPPORTED_PACKAGES: Set<String> = AutoBillNativeInbox.ALL_SUPPORTED_PACKAGES

        fun isServiceEnabled(context: Context): Boolean {
            val appContext = context.applicationContext
            val enabledFlag = try {
                Settings.Secure.getInt(
                    appContext.contentResolver,
                    Settings.Secure.ACCESSIBILITY_ENABLED,
                    0,
                )
            } catch (_: Exception) {
                0
            }
            if (enabledFlag != 1) return false

            val rawServices = try {
                Settings.Secure.getString(
                    appContext.contentResolver,
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                )
            } catch (_: Exception) {
                null
            } ?: return false

            val expected = ComponentName(
                appContext.packageName,
                AutoBillAccessibilityService::class.java.name,
            )
            for (token in rawServices.split(':')) {
                val trimmed = token.trim()
                if (trimmed.isEmpty()) continue
                val parsed = ComponentName.unflattenFromString(trimmed)
                if (parsed == expected) return true
            }
            return false
        }
    }
}
