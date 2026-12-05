package com.tallyisle.app

import android.accessibilityservice.AccessibilityService
import android.app.Notification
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
        applyMonitoredConfig(AutoBillNativeInbox.loadConfig(applicationContext))
    }

    override fun onDestroy() {
        if (activeInstance === this) {
            activeInstance = null
        }
        super.onDestroy()
    }

    private fun applyMonitoredConfig(config: AutoBillNativeConfig) {
        try {
            val info = serviceInfo ?: return
            if (AutoBillNativeInbox.hasWildcardOrNonPackageCustomRegex(config)) {
                info.packageNames = null
            } else {
                val combined = LinkedHashSet<String>(config.monitoredPackages)
                combined.addAll(AutoBillNativeInbox.explicitCustomPackageFilters(config))
                info.packageNames = if (combined.isEmpty()) {
                    arrayOf(packageName)
                } else {
                    combined.toTypedArray()
                }
            }
            serviceInfo = info
        } catch (_: Exception) {
            // Keep static XML package filter if runtime update is rejected on OEM ROM.
        }
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        val pkg = event.packageName?.toString()?.trim().orEmpty()
        if (pkg.isEmpty() || pkg == packageName) return
        val config = AutoBillNativeInbox.loadConfig(applicationContext)
        if (!config.enableAccessibilityCapture) return
        val monitoredBuiltIn = pkg in SUPPORTED_PACKAGES && pkg in config.monitoredPackages
        val unlistedCustomAllowed = pkg !in SUPPORTED_PACKAGES &&
            AutoBillNativeInbox.canInspectUnlistedPackage(pkg, config)
        if (!monitoredBuiltIn && !unlistedCustomAllowed) return

        if (event.eventType == AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED) {
            val parcelable = try {
                event.parcelableData
            } catch (_: Throwable) {
                null
            }
            val notifLines = extractNotificationEventLines(
                className = event.className,
                parcelableNotification = parcelable as? Notification,
                hasNonNotificationParcelable = parcelable != null && parcelable !is Notification,
                eventTexts = event.text,
                contentDescription = event.contentDescription,
            )
            if (notifLines.isEmpty()) return
            val joined = notifLines.joinToString("\n")
            val passed = if (!unlistedCustomAllowed) {
                AutoBillNativeInbox.looksLikePaymentText(
                    joined,
                    config.captureStrictness,
                    config.excludedKeywords,
                    pkg,
                    config.customRegexRules,
                )
            } else {
                !DETAIL_UNPAID_OR_CLOSED_STATUS_REGEX.containsMatchIn(joined) &&
                    CUSTOM_WINDOW_PAYMENT_SIGNAL_REGEX.containsMatchIn(joined) &&
                    AutoBillNativeInbox.matchesCustomRegexOnly(
                        joined,
                        config.excludedKeywords,
                        pkg,
                        config.customRegexRules,
                        config.captureStrictness,
                    )
            }
            if (!passed) return
            AutoBillNativeInbox.ingestCaptured(
                applicationContext,
                CapturedPaymentEvent(
                    packageName = pkg,
                    rawText = joined,
                    capturedAtMs = System.currentTimeMillis(),
                    channel = AutoBillNativeInbox.CHANNEL_ACCESSIBILITY,
                ),
            )
            return
        }

        val collected = ArrayList<String>(32)
        for (seq in event.text) {
            val s = seq?.toString()?.trim().orEmpty()
            appendCollectedNodeText(collected, s)
        }
        val contentDesc = event.contentDescription?.toString()?.trim().orEmpty()
        appendCollectedNodeText(collected, contentDesc)

        var visitedNodes = 0
        val root = rootInActiveWindow
        if (root != null && root.packageName?.toString() == pkg) {
            visitedNodes = collectNodeTexts(root, collected, depth = 0, visited = visitedNodes)
        }
        if (collected.size < MAX_COLLECTED_LINES && visitedNodes < MAX_VISITED_NODES) {
            try {
                for (win in windows) {
                    if (collected.size >= MAX_COLLECTED_LINES || visitedNodes >= MAX_VISITED_NODES) break
                    val winRoot = win?.root ?: continue
                    if (winRoot === root) continue
                    if (winRoot.packageName?.toString() == pkg) {
                        visitedNodes = collectNodeTexts(winRoot, collected, depth = 0, visited = visitedNodes)
                    }
                }
            } catch (_: Exception) {
                // Keep active window nodes when interactive window enumeration is restricted.
            }
        }

        if (collected.isEmpty()) return
        val mergedLines = mergeSplitAccessibilityNodes(collected)
        val joined = mergedLines.joinToString("\n")
        if (isBillListWindow(mergedLines, joined)) return
        if (!unlistedCustomAllowed && isEligibleAccessibilityWindow(mergedLines, joined)) {
            if (!AutoBillNativeInbox.looksLikePaymentText(
                    joined,
                    config.captureStrictness,
                    config.excludedKeywords,
                    pkg,
                    config.customRegexRules,
                )
            ) {
                return
            }
        } else {
            if (DETAIL_UNPAID_OR_CLOSED_STATUS_REGEX.containsMatchIn(joined)) return
            if (!CUSTOM_WINDOW_PAYMENT_SIGNAL_REGEX.containsMatchIn(joined)) return
            if (!AutoBillNativeInbox.matchesCustomRegexOnly(
                    joined,
                    config.excludedKeywords,
                    pkg,
                    config.customRegexRules,
                    config.captureStrictness,
                )
            ) {
                return
            }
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
        out: MutableList<String>,
        depth: Int,
        visited: Int,
    ): Int {
        if (depth > MAX_TREE_DEPTH || out.size >= MAX_COLLECTED_LINES || visited >= MAX_VISITED_NODES) {
            return visited
        }
        var currentVisited = visited + 1
        val nodeText = node.text?.toString()?.trim().orEmpty()
        if (nodeText.length <= MAX_SINGLE_LINE_CHARS) {
            appendCollectedNodeText(out, nodeText)
        }
        val desc = node.contentDescription?.toString()?.trim().orEmpty()
        if (desc.isNotEmpty() && desc != nodeText && desc.length <= MAX_SINGLE_LINE_CHARS) {
            appendCollectedNodeText(out, desc)
        }
        val count = node.childCount
        for (i in 0 until count) {
            if (out.size >= MAX_COLLECTED_LINES || currentVisited >= MAX_VISITED_NODES) break
            val child = node.getChild(i) ?: continue
            currentVisited = collectNodeTexts(child, out, depth + 1, currentVisited)
        }
        return currentVisited
    }

    companion object {
        private const val MAX_COLLECTED_LINES = 140
        private const val MAX_VISITED_NODES = 220
        private const val MAX_TREE_DEPTH = 16
        private const val MAX_SINGLE_LINE_CHARS = 200
        private const val MAX_NOTIFICATION_LINE_CHARS = 2000

        @Volatile
        private var activeInstance: AutoBillAccessibilityService? = null

        /**
         * Extracts strictly notification-owned lines for `TYPE_NOTIFICATION_STATE_CHANGED` without
         * ever scraping `rootInActiveWindow` or interactive `windows` (preventing underlying chat
         * history or bill-list timestamps from polluting or suppressing real notifications).
         */
        internal fun extractNotificationEventLines(
            className: CharSequence?,
            parcelableNotification: Notification?,
            hasNonNotificationParcelable: Boolean = false,
            eventTexts: Iterable<CharSequence?>,
            contentDescription: CharSequence?,
        ): List<String> {
            val cls = className?.toString()?.trim().orEmpty()
            if (parcelableNotification == null &&
                (hasNonNotificationParcelable ||
                    cls.contains("Toast", ignoreCase = true) ||
                    (cls.isNotEmpty() && !cls.contains("Notification", ignoreCase = true)))
            ) {
                return emptyList()
            }
            if (parcelableNotification != null) {
                if (parcelableNotification.flags and (
                        Notification.FLAG_ONGOING_EVENT or Notification.FLAG_FOREGROUND_SERVICE
                    ) != 0
                ) {
                    return emptyList()
                }
                if (AutoBillNotificationListenerService.shouldSkipGroupSummaryNotification(
                        flags = parcelableNotification.flags,
                        hasActiveChildren = false,
                        textLinesCount =
                            AutoBillNotificationListenerService.countNotificationTextLines(
                                parcelableNotification,
                            ),
                    )
                ) {
                    return emptyList()
                }
            }
            val lines = ArrayList<String>(8)
            if (parcelableNotification != null) {
                for (line in AutoBillNotificationListenerService.extractNotificationLines(
                    parcelableNotification,
                )) {
                    if (line.isNotEmpty() && line.length <= MAX_NOTIFICATION_LINE_CHARS) {
                        appendCollectedNodeText(lines, line)
                    }
                }
            }
            for (seq in eventTexts) {
                val s = seq?.toString()?.trim().orEmpty()
                if (s.isNotEmpty() && s.length <= MAX_NOTIFICATION_LINE_CHARS) {
                    appendCollectedNodeText(lines, s)
                }
            }
            val desc = contentDescription?.toString()?.trim().orEmpty()
            if (desc.isNotEmpty() && desc.length <= MAX_NOTIFICATION_LINE_CHARS) {
                appendCollectedNodeText(lines, desc)
            }
            return lines
        }

        internal fun appendCollectedNodeText(out: MutableList<String>, candidate: String) {
            if (candidate.isEmpty() || out.size >= MAX_COLLECTED_LINES) return
            // Only suppress immediate consecutive identical text (e.g. wrapper View + leaf TextView),
            // NEVER dropping non-adjacent repeated digits (`["¥", "18", ".", "18"]`) or a field value
            // matching the page header (`["瑞幸咖啡", ..., "商户全称", "瑞幸咖啡", "收单机构"]`) (`P0-4`).
            if (out.isNotEmpty() && out.last() == candidate && candidate != ".") {
                return
            }
            out.add(candidate)
        }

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
        private val DETAIL_FIELD_LABEL_REGEX = Regex(
            """^(?:当前状态|交易状态|收款状态|退款状态|商品说明|商品名称|商品详情|商品|商户全称|商户名称|收单机构|清算机构|服务商|收款方|收款方全称|对方账户|付款方|交易对象|摘要|交易类型|支付说明|付款说明|备注|转账备注|收款方备注|支付方式|付款方式|扣款账户|收款账户|入账账户|交易方式|提现到|提现至|支付时间|付款时间|交易时间|创建时间|到账时间|收款时间|转账时间|退款时间|交易单号|订单号|商户单号|商家订单号|流水号|凭证号|账单分类|付款金额|支付金额|实付金额|消费金额|收款金额|退款金额|转账金额|订单金额|商品金额|优惠|立减|随机立减|红包抵扣)[：:]?$""",
        )
        private val DETAIL_MERGED_KEY_PREFIX_REGEX = Regex(
            """^(?:当前状态|交易状态|商品说明|商品名称|商品详情|商品|商户全称|商户名称|收单机构|清算机构|服务商|收款方|支付方式|付款方式|支付时间|创建时间|到账时间|交易单号|订单号|商户单号|流水号|凭证号|账单分类|备注|转账备注|收款方备注)[：:]""",
        )
        private val CUSTOM_WINDOW_PAYMENT_SIGNAL_REGEX = Regex(
            """[¥￥$€£]|(?:元|美元|港币|港元|欧元|英镑|日元|CNY|RMB|USD|HKD|EUR|GBP|JPY)|(?:支付|付款|消费|扣款|实付|实扣|收款|入账|到账|转账|退款)""",
            RegexOption.IGNORE_CASE,
        )
        private val STANDALONE_LIST_TIMESTAMP_ROW_REGEX = Regex(
            """^(?:(?:今天|昨天|前天)\s*\d{1,2}:\d{2}(?::\d{2})?|(?:20\d{2}[-年/.])?\d{1,2}[-月/.]\d{1,2}日?\s+\d{1,2}:\d{2}(?::\d{2})?)$""",
        )
        private val BILL_LIST_FILTER_HEADER_REGEX = Regex(
            """^(?:全部账单|账单列表|交易记录|收支明细|零钱明细|账户明细|历史账单)$|(?:(?:20\d{2}年)?\d{1,2}月|本月)\s*(?:支出|共支出)[^\n]{0,30}(?:收入|共收入)|筛\s*选\s*(?:全部交易|分类|收支)""",
            RegexOption.MULTILINE,
        )
        private val DETAIL_PAGE_TITLE_ANCHOR_REGEX = Regex(
            """账单详情|交易详情|收款详情|红包详情|退款详情""",
        )
        private val DETAIL_ORDER_OR_CATEGORY_FIELD_REGEX = Regex(
            """(?:交易单号|订单号|商户单号|商家订单号|账单分类)[：:\s]""",
        )
        private val DETAIL_STATUS_OR_TIME_FIELD_REGEX = Regex(
            """(?:当前状态|交易状态|支付时间|创建时间|到账时间)[：:\s]""",
        )
        private val DETAIL_VALID_COMPLETION_STATUS_REGEX = Regex(
            """支付成功|付款成功|成功付款|交易成功|扣款成功|消费成功|收款成功|成功收款|收款到账|已支付|已付款|已收款|已收钱|已存入零钱|转账成功|还款成功|提现成功|充值成功|退款成功|退款到账|已全额退款|已退款|已原路退回""",
        )
        private val DETAIL_UNPAID_OR_CLOSED_STATUS_REGEX = Regex(
            """待付款|等待付款|未付款|支付失败|付款失败|扣款失败|交易失败|交易关闭|订单已?关闭|订单已?取消|取消支付""",
        )

        /**
         * Rejoins split cashier amount views (e.g. `["-"] + ["¥"] + ["18"] + [".50"]` -> `"-¥18.50"`,
         * `["支付成功", "18.50", "元"]` -> `["支付成功", "18.50元"]`) AND adjacent detail-page
         * `label + value` pairs (e.g. `["当前状态", "支付成功"]` -> `"当前状态：支付成功"`,
         * `["商品说明", "生椰拿铁"]` -> `"商品说明：生椰拿铁"`,
         * `["支付时间", "2026-12-04 08:35:12"]` -> `"支付时间：2026-12-04 08:35:12"`).
         */
        internal fun mergeSplitAccessibilityNodes(rawLines: Collection<String>): List<String> {
            val items = rawLines.map { it.trim() }.filter { it.isNotEmpty() }
            if (items.size <= 1) return items
            val amountMerged = ArrayList<String>(items.size)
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
                amountMerged.add(cur)
                i += 1
            }

            if (amountMerged.size <= 1) return amountMerged
            val out = ArrayList<String>(amountMerged.size)
            var j = 0
            while (j < amountMerged.size) {
                val cur = amountMerged[j]
                if (DETAIL_FIELD_LABEL_REGEX.matches(cur) && j + 1 < amountMerged.size) {
                    val next = amountMerged[j + 1]
                    if (!DETAIL_FIELD_LABEL_REGEX.matches(next) &&
                        !DETAIL_MERGED_KEY_PREFIX_REGEX.containsMatchIn(next) &&
                        !DETAIL_PAGE_TITLE_ANCHOR_REGEX.matches(next)
                    ) {
                        val cleanKey = cur.trimEnd('：', ':')
                        out.add("$cleanKey：$next")
                        j += 2
                        continue
                    }
                }
                out.add(cur)
                j += 1
            }
            return out
        }

        private val LIST_SIGNED_AMOUNT_ROW_REGEX = Regex(
            """^[+-]\s*(?:[¥￥$€£]|HK\$|US\$)?\s*(?:\d{1,3}(?:,\d{3})+|\d+)\.\d{2}\s*元?$""",
        )

        internal fun isBillListWindow(mergedLines: List<String>, joined: String): Boolean {
            if (BILL_LIST_FILTER_HEADER_REGEX.containsMatchIn(joined)) return true
            var standaloneTimestamps = 0
            var signedAmountRows = 0
            for (line in mergedLines) {
                val trimmed = line.trim()
                if (STANDALONE_LIST_TIMESTAMP_ROW_REGEX.matches(trimmed)) {
                    standaloneTimestamps += 1
                    if (standaloneTimestamps >= 3) return true
                } else if (LIST_SIGNED_AMOUNT_ROW_REGEX.matches(trimmed)) {
                    signedAmountRows += 1
                }
            }
            val hasSingleDetailAnchor = DETAIL_PAGE_TITLE_ANCHOR_REGEX.containsMatchIn(joined) ||
                DETAIL_ORDER_OR_CATEGORY_FIELD_REGEX.containsMatchIn(joined)
            if (!hasSingleDetailAnchor && standaloneTimestamps >= 2) return true
            if (!hasSingleDetailAnchor && standaloneTimestamps >= 1 && signedAmountRows >= 2) return true
            return false
        }

        /**
         * Dual-mode accessibility window gate:
         * - Rejects multi-row bill list pages (`>= 3` standalone timestamps or monthly filter headers);
         * - Mode A: cashier completion screen ([CASHIER_COMPLETION_REGEX]);
         * - Mode B: historical bill / red-packet / collection / refund detail screen with a valid
         *   completion status and zero unpaid/closed status markers.
         */
        internal fun isEligibleAccessibilityWindow(
            mergedLines: List<String>,
            joined: String,
        ): Boolean {
            if (isBillListWindow(mergedLines, joined)) return false
            if (DETAIL_UNPAID_OR_CLOSED_STATUS_REGEX.containsMatchIn(joined)) return false
            if (CASHIER_COMPLETION_REGEX.containsMatchIn(joined)) return true
            val hasDetailAnchor = DETAIL_PAGE_TITLE_ANCHOR_REGEX.containsMatchIn(joined) ||
                (DETAIL_ORDER_OR_CATEGORY_FIELD_REGEX.containsMatchIn(joined) &&
                    DETAIL_STATUS_OR_TIME_FIELD_REGEX.containsMatchIn(joined))
            if (!hasDetailAnchor) return false
            return DETAIL_VALID_COMPLETION_STATUS_REGEX.containsMatchIn(joined)
        }

        fun syncActivePackageFilter(context: Context) {
            val svc = activeInstance ?: return
            val cfg = AutoBillNativeInbox.loadConfig(context.applicationContext)
            svc.applyMonitoredConfig(cfg)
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
