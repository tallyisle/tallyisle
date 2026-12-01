package com.tallyisle.app

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import java.math.BigDecimal
import java.math.RoundingMode
import java.util.Locale

/** One raw payment text captured by the notification listener or the accessibility service. */
data class CapturedPaymentEvent(
    val packageName: String,
    val rawText: String,
    val capturedAtMs: Long,
    val channel: String? = null,
) {
    fun toMap(): Map<String, Any?> {
        val map = LinkedHashMap<String, Any?>()
        map["packageName"] = packageName
        map["rawText"] = rawText
        map["capturedAtMs"] = capturedAtMs
        map["channel"] = channel
        return map
    }
}

/** Selectable category / asset option mirrored from Flutter for the native prompt overlay. */
data class PromptOption(
    val id: Int,
    val name: String,
    val recordType: Int?,
)

/** Android-side snapshot of `AutoBillSettings` pushed by `syncAndroidAutoBillConfig`. */
data class AutoBillNativeConfig(
    val enableNotificationCapture: Boolean,
    val enableAccessibilityCapture: Boolean,
    val promptMode: String,
    val categories: List<PromptOption>,
    val assets: List<PromptOption>,
    val captureStrictness: String = AutoBillNativeInbox.STRICTNESS_STRICT,
    val excludedKeywords: List<String> = emptyList(),
)

/**
 * Process-wide inbox shared by `AutoBillNotificationListenerService` and
 * `AutoBillAccessibilityService` (`SharedPreferences("tallyisle_automation_inbox")`).
 *
 * Responsibilities:
 *  - business switches / prompt mode / category+asset cache pushed from Flutter,
 *  - cross-channel 15 second de-duplication of captured payment texts,
 *  - persistent queues for captured events, shared payloads and prompt actions that could not be
 *    delivered live to a Flutter engine,
 *  - live listeners registered by [AutomationBridge] while the Flutter engine is attached.
 */
object AutoBillNativeInbox {
    const val PREFS_NAME = "tallyisle_automation_inbox"
    const val CHANNEL_NOTIFICATION = "notification"
    const val CHANNEL_ACCESSIBILITY = "accessibility"
    const val PROMPT_MODE_NOTIFICATION = "notification"
    const val PROMPT_MODE_OVERLAY = "overlay"
    const val PROMPT_MODE_SILENT = "silent"
    const val STRICTNESS_STRICT = "strict"
    const val STRICTNESS_BALANCED = "balanced"
    const val STRICTNESS_RELAXED = "relaxed"
    const val DEDUP_WINDOW_MS = 15_000L

    private const val KEY_CAPTURED_EVENTS = "captured_events_json"
    private const val KEY_SHARED_PAYLOADS = "shared_payloads_json"
    private const val KEY_PROMPT_ACTIONS = "prompt_actions_json"
    private const val KEY_ENABLE_NOTIFICATION = "enable_notification_capture"
    private const val KEY_ENABLE_ACCESSIBILITY = "enable_accessibility_capture"
    private const val KEY_PROMPT_MODE = "prompt_mode"
    private const val KEY_CAPTURE_STRICTNESS = "capture_strictness"
    private const val KEY_EXCLUDED_KEYWORDS = "excluded_keywords_json"
    private const val KEY_CATEGORIES = "categories_json"
    private const val KEY_ASSETS = "assets_json"
    private const val MAX_QUEUED = 50
    private const val MAX_EXCLUDED_KEYWORDS = 50
    private const val MAX_EXCLUDED_KEYWORD_LEN = 40

    val PAYMENT_APP_PACKAGES: Set<String> = setOf(
        "com.tencent.mm",
        "com.eg.android.AlipayGphone",
        "com.unionpay",
        "cn.gov.pbc.dcep",
        "com.jingdong.app.mall",
        "com.jd.jrapp",
        "com.sankuai.meituan",
        "com.sankuai.meituan.takeoutnew",
        "com.xunmeng.pinduoduo",
        "com.taobao.taobao",
        "com.ss.android.ugc.aweme",
        "com.ss.android.ugc.aweme.lite",
    )

    val BANK_APP_PACKAGES: Set<String> = setOf(
        "com.icbc",
        "com.chinamworld.main",
        "com.android.bankabc",
        "com.chinamworld.bocmbci",
        "cmb.pb",
        "com.cmbchina.ccd.pluto.cmbActivity",
        "com.bankcomm.Bankcomm",
        "com.bankcomm.maidanba",
        "com.yitong.mbank.psbc",
        "com.ecitic.bank.mobile",
        "com.citiccard.mobilebank",
        "com.cebbank.mobile.cemb",
        "cn.com.spdb.mobilebank.per",
        "cn.com.cmbc.newmbank",
        "com.cib.cibmb",
        "com.pingan.paces.ccms",
        "com.cgbchina.xpt",
        "com.zabank.app",
    )

    val SMS_APP_PACKAGES: Set<String> = setOf(
        "com.android.mms",
        "com.google.android.apps.messaging",
        "com.samsung.android.messaging",
        "com.huawei.message",
        "com.hihonor.mms",
        "com.oplus.mms",
        "com.coloros.mms",
        "com.vivo.message",
        "com.xiaomi.mms",
        "com.miui.mms",
    )

    val ALL_SUPPORTED_PACKAGES: Set<String> =
        PAYMENT_APP_PACKAGES + BANK_APP_PACKAGES + SMS_APP_PACKAGES

    private val OTP_NOISE_REGEX = Regex("""验证码|动态码|校验码""")
    private val TRAILING_LOYALTY_TAIL_REGEX = Regex(
        """[，,。；;！!\s]*(?:点击|立即|去|点此)?领取\s*\d*\s*(?:个|份|笔)?(?:支付宝|微信|支付|会员|消费)?(?:积分|能量|奖励金|立减金)(?:吧)?[。！!>》\s]*$""",
    )
    private val UNPAID_OR_FAILED_REGEX = Regex(
        """待付款|等待付款|等待买家付款|未付款|请尽快支付|请在.{0,12}内(?:完成)?支付|支付失败|付款失败|扣款失败|交易失败|交易关闭|订单已?关闭|订单已?取消|取消支付""",
    )
    private val MARKETING_PROMO_REGEX = Regex(
        """玩赚中心|活动邀请|任务达标|抽奖|立抽|抽最高|赢最高|最高可?(?:抽|赢|减|领|享|得|借)|瓜分|中奖|点我|点击领取|立即领取|免费领|待领取|快去领取|去使用|立即使用|限时抢|秒杀|拼团|0元购|免单机会|膨胀|神券|领券|送您一张|获得.{0,12}(?:券|红包|机会|资格)|消费满\s*\d|满\s*\d+(?:\.\d+)?\s*(?:元)?\s*[减返赠抽送]|最高可借|可借额度|授信额度|备用金|年化收益|七日年化|昨日收益|万份收益|体验金|免费保额|赠险|生意兴隆|财源不断|财源广进|已发货|派送中|已签收|取件码|驿站|套餐余量|剩余流量|通用流量|(?:\d+(?:\.\d+)?\s*元起)\s*(?:优惠券|代金券|消费券|立减券|折扣券|住|订|飞|游|抢|享)|(?:送您|赠送您?|送你|免费送).{0,12}(?:优惠券|代金券|消费券|立减券|折扣券|出行券|酒店券|机票券|红包)|真划算|限时特惠|拒收请?回复|退订请?回|回\s*[A-Za-z0-9]{1,4}\s*退订|回复\s*[A-Za-z0-9]{1,4}\s*(?:退订|拒收)?$""",
    )
    private val REPAYMENT_COMPLETED_REGEX = Regex("""还款成功|已自动还款|已还款""")
    private val PERIODIC_SUMMARY_DIGEST_REGEX = Regex(
        """周账单|月账单|年账单|年度账单|日账单|账单汇总|收款汇总|经营汇总|收款分析|经营分析|账单分析|消费分析|收支分析|资产分析|消费周报|消费月报|收支周报|收支月报|记账周报|记账月报|收款日报|收款周报|收款月报|经营日报|经营周报|经营月报|查看更多.{0,10}(?:分析|周报|月报|日报|年报|报表|账单|汇总)|(?:近|最近|过去)\s*(?:一?周|七天|7天|半个月|一?个月|30天|一年).{0,16}(?:月付|二维码|经营|商家|累计|共|总计)?(?:收款|消费|支出|入账|收入|账单)|(?:上周|上月|本周|本月|今年|昨日|昨天)[^\n，,。；;]{0,14}(?:(?:二维码|经营|商家|门店)(?:累计|共|合计|总计)?|(?:累计|共|合计|总计))(?:收款|消费|支出|收入|入账|收益)|(?:上周|上月|本周|本月)(?!\s*\d)[^\n\d，,。；;]{0,10}(?:收款|消费|支出|收入|入账|收益)|(?:\d{4}年)?(?<!\d)\d{1,2}月(?!\s*(?:\d|[日号]|份?(?:电费|水费|燃气|话费|宽带|物业|房租)))[^\n，,。；;！!？?]{0,16}(?:二维码|经营|商家|个人|门店)?(?:累计|共|合计|总计)?(?:收款(?!到账|成功)|消费|支出|收入|入账|进账|交易(?!成功|提醒)|账单|月报|汇总)""",
    )
    private val CREDIT_BILL_REMINDER_REGEX = Regex(
        """(?:本期|当期|本月|\d{1,2}月)账单.{0,20}(?:应还|最低还款|已出)|月付.{0,8}账单提醒|花呗.{0,8}账单|白条.{0,8}账单|最低还款|距离还款日|最后还款日|到期还款日|还款提醒|账单日提醒""",
    )
    private val STRICT_VOUCHER_CONTEXT_REGEX = Regex(
        """微信支付凭证|微信支付|微信转账|支付宝通知|云闪付通知|数字人民币|抖音支付|付款成功|支付成功|交易成功|扣款成功|消费成功|收款成功|成功收款|二维码收款到账|收款到账|转账成功|退款成功|还款成功|已自动还款|自动扣款|入账成功|到账成功|充值成功|提现成功|交易提醒|动账通知|动账提醒|消费提醒|消费通知|付款通知|收款通知|扣款通知|入账通知|支付方式|付款方式|扣款账户|收款账户|入账账户|收款方|商户名称|当前状态""",
    )
    private val BALANCED_PAYMENT_CONTEXT_REGEX = Regex(
        """微信支付|支付宝|云闪付|数字人民币|抖音支付|京东支付|美团支付|付款|实付|支付|消费|扣款|支出|转出|转账|收款|收到|收入|入账|到账|存入|还款|提现|退回|退款|账单|订单|商户|收款方|交易|尾号|账户|储蓄卡|借记卡|信用卡|银行卡|花呗|白条|月付|零钱|余额宝|红包|扫码|买单|缴费|充值""",
    )
    private val SCRUB_INTERFERENCE_REGEX = Regex(
        """(?:可用余额|账户余额|当前余额|余额|可用额度|信用额度|总额度|额度|最低还款额|最低还款金额|最低还款|立减券|优惠券|代金券|消费券|随机立减|红包抵扣|立减|优惠|消费满|满减|立抽|抽最高|手续费)[：:\s]*(?:人民币|CNY|RMB)?\s*[+-]?[¥￥]?\s*\d[\d,]*(?:\.\d+)?\s*元?""",
    )
    private val SCRUB_SUFFIX_COUPON_REGEX = Regex(
        """[+-]?[¥￥]?\s*\d[\d,]*(?:\.\d+)?\s*元?(?:起|无门槛|专属|大额)?\s*(?:立减券|优惠券|代金券|消费券|折扣券)""",
    )
    private val SCRUB_BALANCE_ONLY_REGEX = Regex(
        """(?:可用余额|账户余额|当前余额|余额)[：:\s]*(?:人民币|CNY|RMB)?\s*[+-]?[¥￥]?\s*\d[\d,]*(?:\.\d+)?\s*元?""",
    )
    private val EXPLICIT_ACTION_AMOUNT_REGEX = Regex(
        """(?:(?:付款|实付|消费(?!满|券|金)|支付(?!宝|方式)|扣款|支出|转出|转账|收款|收到|收入|入账|到账|存入|还款|提现|退回|退款)(?:金额|成功|到账)?|订单金额|交易金额|入账金额|支付金额)[：:\s]*(?:人民币|CNY|RMB)?\s*[+-]?\s*[¥￥]?\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])\s*元?""",
    )
    private val AMOUNT_BEFORE_ACTION_REGEX = Regex(
        """(?:有一笔|发生一笔|完成一笔|新增一笔)\s*(?:人民币|CNY|RMB)?\s*[+-]?\s*[¥￥]?\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])\s*元的?(?:支出|消费|付款|扣款|转出|收款|收入|入账|到账|退款)""",
    )
    private val AMOUNT_AFTER_SYMBOL = Regex(
        """[+-]?\s*[¥￥]\s*[+-]?\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])""",
    )
    private val SIGNED_DECIMAL_AMOUNT_REGEX = Regex(
        """[+-]\s*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{2})(?![\d.])""",
    )
    private val AMOUNT_BEFORE_YUAN = Regex(
        """((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])\s*元""",
    )
    private val STRICT_STANDALONE_LINE_REGEX = Regex(
        """^(?:[+-]\s*[¥￥]?|[+-]?\s*[¥￥])\s*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{1,2})(?![\d.])$""",
    )
    private val RELAXED_STANDALONE_LINE_REGEX = Regex(
        """^[+-]?\s*[¥￥]?\s*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{1,2})(?![\d.])$""",
    )

    @Volatile
    private var lastKnownStrictness: String = STRICTNESS_STRICT

    @Volatile
    private var lastKnownExcludedKeywords: List<String> = emptyList()

    /** Live delivery hooks, non-null only while a Flutter engine is attached. */
    @Volatile
    internal var eventListener: ((CapturedPaymentEvent) -> Boolean)? = null

    @Volatile
    internal var sharedListener: ((Map<String, Any?>) -> Boolean)? = null

    @Volatile
    internal var actionListener: ((Map<String, Any?>) -> Boolean)? = null

    private val lock = Any()

    private class Fingerprint(
        val packageName: String,
        val amounts: Set<String>,
        val textKey: String,
        val channel: String?,
        var seenAtMs: Long,
    )

    private val recentFingerprints = ArrayList<Fingerprint>()

    private fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    // ---------------------------------------------------------------- config

    private fun normalizeStrictness(raw: String?): String = when (raw?.trim()?.lowercase()) {
        STRICTNESS_BALANCED -> STRICTNESS_BALANCED
        STRICTNESS_RELAXED -> STRICTNESS_RELAXED
        else -> STRICTNESS_STRICT
    }

    private fun normalizeExcludedKeywords(raw: Iterable<String?>): List<String> {
        val out = ArrayList<String>()
        val seen = HashSet<String>()
        for (item in raw) {
            var kw = item?.trim().orEmpty()
            if (kw.isEmpty()) continue
            if (kw.codePointCount(0, kw.length) > MAX_EXCLUDED_KEYWORD_LEN) {
                val endOffset = kw.offsetByCodePoints(0, MAX_EXCLUDED_KEYWORD_LEN)
                kw = kw.substring(0, endOffset).trim()
                if (kw.isEmpty()) continue
            }
            if (seen.add(kw.lowercase(Locale.ROOT))) {
                out.add(kw)
                if (out.size >= MAX_EXCLUDED_KEYWORDS) break
            }
        }
        return out
    }

    private fun keywordsToJson(keywords: List<String>): JSONArray {
        val arr = JSONArray()
        for (kw in keywords) arr.put(kw)
        return arr
    }

    private fun keywordsFromJson(raw: String?): List<String> {
        if (raw.isNullOrBlank()) return emptyList()
        return try {
            val arr = JSONArray(raw)
            val items = ArrayList<String?>(arr.length())
            for (i in 0 until arr.length()) {
                val v = arr.opt(i)
                if (v != null && v != JSONObject.NULL) {
                    items.add(v.toString())
                }
            }
            normalizeExcludedKeywords(items)
        } catch (_: Exception) {
            emptyList()
        }
    }

    fun saveConfig(
        context: Context,
        enableNotificationCapture: Boolean,
        enableAccessibilityCapture: Boolean,
        promptMode: String,
        categories: List<Map<*, *>>,
        assets: List<Map<*, *>>,
        captureStrictness: String = STRICTNESS_STRICT,
        excludedKeywords: List<String> = emptyList(),
    ) {
        val mode = when (promptMode) {
            PROMPT_MODE_OVERLAY, PROMPT_MODE_SILENT -> promptMode
            else -> PROMPT_MODE_NOTIFICATION
        }
        val normalizedStrictness = normalizeStrictness(captureStrictness)
        val normalizedExcluded = normalizeExcludedKeywords(excludedKeywords)
        lastKnownStrictness = normalizedStrictness
        lastKnownExcludedKeywords = normalizedExcluded
        synchronized(lock) {
            prefs(context).edit()
                .putBoolean(KEY_ENABLE_NOTIFICATION, enableNotificationCapture)
                .putBoolean(KEY_ENABLE_ACCESSIBILITY, enableAccessibilityCapture)
                .putString(KEY_PROMPT_MODE, mode)
                .putString(KEY_CAPTURE_STRICTNESS, normalizedStrictness)
                .putString(KEY_EXCLUDED_KEYWORDS, keywordsToJson(normalizedExcluded).toString())
                .putString(KEY_CATEGORIES, optionsToJson(categories).toString())
                .putString(KEY_ASSETS, optionsToJson(assets).toString())
                .commit()
        }
    }

    fun loadConfig(context: Context): AutoBillNativeConfig {
        val p = prefs(context)
        val strictness = normalizeStrictness(
            p.getString(KEY_CAPTURE_STRICTNESS, STRICTNESS_STRICT),
        )
        val excluded = keywordsFromJson(p.getString(KEY_EXCLUDED_KEYWORDS, null))
        lastKnownStrictness = strictness
        lastKnownExcludedKeywords = excluded
        return AutoBillNativeConfig(
            enableNotificationCapture = p.getBoolean(KEY_ENABLE_NOTIFICATION, true),
            enableAccessibilityCapture = p.getBoolean(KEY_ENABLE_ACCESSIBILITY, true),
            promptMode = p.getString(KEY_PROMPT_MODE, PROMPT_MODE_NOTIFICATION)
                ?: PROMPT_MODE_NOTIFICATION,
            categories = optionsFromJson(p.getString(KEY_CATEGORIES, null)),
            assets = optionsFromJson(p.getString(KEY_ASSETS, null)),
            captureStrictness = strictness,
            excludedKeywords = excluded,
        )
    }

    private fun optionsToJson(raw: List<Map<*, *>>): JSONArray {
        val arr = JSONArray()
        for (item in raw) {
            val id = (item["id"] as? Number)?.toInt() ?: continue
            val name = (item["name"] as? String)?.trim().orEmpty()
            if (name.isEmpty()) continue
            val obj = JSONObject()
            obj.put("id", id)
            obj.put("name", name)
            val type = (item["recordType"] as? Number)?.toInt()
                ?: (item["type"] as? Number)?.toInt()
            if (type != null) obj.put("recordType", type)
            arr.put(obj)
        }
        return arr
    }

    private fun optionsFromJson(raw: String?): List<PromptOption> {
        if (raw.isNullOrBlank()) return emptyList()
        return try {
            val arr = JSONArray(raw)
            val out = ArrayList<PromptOption>(arr.length())
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val name = obj.optString("name", "")
                if (name.isEmpty() || !obj.has("id")) continue
                out.add(
                    PromptOption(
                        id = obj.optInt("id"),
                        name = name,
                        recordType = if (obj.has("recordType")) obj.optInt("recordType") else null,
                    ),
                )
            }
            out
        } catch (_: Exception) {
            emptyList()
        }
    }

    // ------------------------------------------------------- captured events

    private fun hasPositiveGroup1(regex: Regex, input: String): Boolean {
        for (match in regex.findAll(input)) {
            val digits = match.groupValues.getOrNull(1)?.replace(",", "")?.trim().orEmpty()
            if (digits.isEmpty()) continue
            try {
                if (BigDecimal(digits) > BigDecimal.ZERO) return true
            } catch (_: NumberFormatException) {
                // Ignore malformed numerals.
            }
        }
        return false
    }

    private fun stripTrailingLoyaltyTail(text: String): String =
        text.split('\n')
            .map { it.replace(TRAILING_LOYALTY_TAIL_REGEX, "").trimEnd() }
            .filter { it.isNotBlank() }
            .joinToString("\n")
            .trim()

    internal fun looksLikePaymentText(
        text: String,
        strictness: String = lastKnownStrictness,
        excludedKeywords: List<String> = lastKnownExcludedKeywords,
    ): Boolean {
        val normalized = text.replace("\r\n", "\n").trim()
        if (normalized.isEmpty()) return false
        if (excludedKeywords.isNotEmpty()) {
            val lowerText = normalized.lowercase(Locale.ROOT)
            for (rawKw in excludedKeywords) {
                val kw = rawKw.trim().lowercase(Locale.ROOT)
                if (kw.isNotEmpty() && lowerText.contains(kw)) return false
            }
        }
        if (OTP_NOISE_REGEX.containsMatchIn(normalized)) return false

        val sanitized = stripTrailingLoyaltyTail(normalized)
        if (sanitized.isEmpty() || sanitized.none { it in '0'..'9' }) return false

        val mode = normalizeStrictness(strictness)
        if (mode != STRICTNESS_RELAXED) {
            if (UNPAID_OR_FAILED_REGEX.containsMatchIn(sanitized) ||
                MARKETING_PROMO_REGEX.containsMatchIn(sanitized)
            ) {
                return false
            }
            if (!REPAYMENT_COMPLETED_REGEX.containsMatchIn(sanitized) &&
                (PERIODIC_SUMMARY_DIGEST_REGEX.containsMatchIn(sanitized) ||
                    CREDIT_BILL_REMINDER_REGEX.containsMatchIn(sanitized))
            ) {
                return false
            }
        }

        val scrubbed = sanitized
            .replace(SCRUB_INTERFERENCE_REGEX, " ")
            .replace(SCRUB_SUFFIX_COUPON_REGEX, " ")

        if (hasPositiveGroup1(EXPLICIT_ACTION_AMOUNT_REGEX, scrubbed) ||
            hasPositiveGroup1(AMOUNT_BEFORE_ACTION_REGEX, scrubbed)
        ) {
            return true
        }

        val hasContext = when (mode) {
            STRICTNESS_STRICT -> STRICT_VOUCHER_CONTEXT_REGEX.containsMatchIn(sanitized)
            STRICTNESS_BALANCED ->
                STRICT_VOUCHER_CONTEXT_REGEX.containsMatchIn(sanitized) ||
                    BALANCED_PAYMENT_CONTEXT_REGEX.containsMatchIn(sanitized)
            else -> true
        }

        if (hasContext) {
            if (hasPositiveGroup1(AMOUNT_AFTER_SYMBOL, scrubbed) ||
                hasPositiveGroup1(SIGNED_DECIMAL_AMOUNT_REGEX, scrubbed)
            ) {
                return true
            }
            if (mode != STRICTNESS_STRICT && hasPositiveGroup1(AMOUNT_BEFORE_YUAN, scrubbed)) {
                return true
            }
            val lineRegex = if (mode == STRICTNESS_RELAXED) {
                RELAXED_STANDALONE_LINE_REGEX
            } else {
                STRICT_STANDALONE_LINE_REGEX
            }
            for (rawLine in sanitized.split('\n')) {
                val line = rawLine.trim()
                if (line.isNotEmpty() && hasPositiveGroup1(lineRegex, line)) return true
            }
        }

        if (mode == STRICTNESS_RELAXED) {
            val balanceScrubbed = sanitized.replace(SCRUB_BALANCE_ONLY_REGEX, " ")
            if (hasPositiveGroup1(AMOUNT_AFTER_SYMBOL, balanceScrubbed) ||
                hasPositiveGroup1(AMOUNT_BEFORE_YUAN, balanceScrubbed)
            ) {
                return true
            }
        }
        return false
    }

    /**
     * Entry point for both capture channels. Applies the business switch of the channel, the
     * payment-text heuristic and the cross-channel 15 second de-duplication, then delivers the
     * event live or persists it. Returns `true` when the event was accepted.
     */
    fun ingestCaptured(context: Context, event: CapturedPaymentEvent): Boolean {
        val appContext = context.applicationContext
        val config = loadConfig(appContext)
        val allowed = when (event.channel) {
            CHANNEL_NOTIFICATION -> config.enableNotificationCapture
            CHANNEL_ACCESSIBILITY -> config.enableAccessibilityCapture
            else -> true
        }
        if (!allowed) return false
        if (!looksLikePaymentText(event.rawText, config.captureStrictness, config.excludedKeywords)) {
            return false
        }
        if (isDuplicate(event)) return false

        val listener = eventListener
        if (listener != null && listener(event)) return true
        persistEvent(appContext, event)
        if (listener == null && config.promptMode != PROMPT_MODE_SILENT) {
            AutoBillPromptNotifier.postCaptureFallback(appContext)
        }
        return true
    }

    private fun extractAmounts(text: String): Set<String> {
        val out = LinkedHashSet<String>()
        for (regex in listOf(AMOUNT_AFTER_SYMBOL, AMOUNT_BEFORE_YUAN)) {
            for (match in regex.findAll(text)) {
                val digits = match.groupValues[1].replace(",", "")
                try {
                    out.add(BigDecimal(digits).setScale(2, RoundingMode.HALF_UP).toPlainString())
                } catch (_: NumberFormatException) {
                    // Ignore malformed numerals.
                }
            }
        }
        return out
    }

    private fun isDuplicate(event: CapturedPaymentEvent): Boolean {
        val now = event.capturedAtMs
        val amounts = extractAmounts(event.rawText)
        val textKey = event.rawText.filterNot { it.isWhitespace() }
        synchronized(lock) {
            recentFingerprints.removeAll { now - it.seenAtMs !in 0 until DEDUP_WINDOW_MS }
            for (fp in recentFingerprints) {
                if (fp.packageName != event.packageName) continue
                // Cross-channel merge: the richer notification payload always wins, so a sparse
                // accessibility scrape never suppresses a notification that arrives after it.
                if (fp.channel != event.channel &&
                    event.channel == CHANNEL_NOTIFICATION
                ) {
                    continue
                }
                val sameAmount = amounts.isNotEmpty() && fp.amounts.any { it in amounts }
                if (sameAmount || fp.textKey == textKey) {
                    fp.seenAtMs = now
                    return true
                }
            }
            recentFingerprints.add(
                Fingerprint(event.packageName, amounts, textKey, event.channel, now),
            )
            return false
        }
    }

    fun persistEvent(context: Context, event: CapturedPaymentEvent) {
        val obj = JSONObject()
        obj.put("packageName", event.packageName)
        obj.put("rawText", event.rawText)
        obj.put("capturedAtMs", event.capturedAtMs)
        if (event.channel != null) obj.put("channel", event.channel)
        enqueueJson(context, KEY_CAPTURED_EVENTS, obj)
    }

    fun consumePersistedEvents(context: Context): List<CapturedPaymentEvent> {
        val out = ArrayList<CapturedPaymentEvent>()
        for (obj in consumeJson(context, KEY_CAPTURED_EVENTS)) {
            val text = obj.optString("rawText", "").trim()
            if (text.isEmpty()) continue
            out.add(
                CapturedPaymentEvent(
                    packageName = obj.optString("packageName", "").trim(),
                    rawText = text,
                    capturedAtMs = obj.optLong("capturedAtMs", 0L),
                    channel = if (obj.has("channel")) obj.optString("channel") else null,
                ),
            )
        }
        return out
    }

    // ------------------------------------------------------- shared payloads

    fun enqueueSharedPayload(context: Context, payload: Map<String, Any?>) {
        enqueueJson(context, KEY_SHARED_PAYLOADS, mapToJson(payload))
    }

    fun consumeSharedPayloads(context: Context): List<Map<String, Any?>> =
        consumeJson(context, KEY_SHARED_PAYLOADS).map { jsonToMap(it) }

    // -------------------------------------------------------- prompt actions

    fun enqueuePromptAction(context: Context, action: Map<String, Any?>) {
        enqueueJson(context, KEY_PROMPT_ACTIONS, mapToJson(action))
    }

    fun consumePromptActions(context: Context): List<Map<String, Any?>> =
        consumeJson(context, KEY_PROMPT_ACTIONS).map { jsonToMap(it) }

    /**
     * Delivers a prompt action to the live Flutter engine, or queues it when none is attached.
     * Returns `true` when handed to a live engine.
     */
    fun dispatchPromptAction(context: Context, action: Map<String, Any?>): Boolean {
        val listener = actionListener
        if (listener != null && listener(action)) return true
        enqueuePromptAction(context, action)
        return false
    }

    // ------------------------------------------------------------ JSON queue

    private fun enqueueJson(context: Context, key: String, obj: JSONObject) {
        synchronized(lock) {
            val p = prefs(context)
            val existing = parseArray(p.getString(key, null))
            existing.put(obj)
            val trimmed = if (existing.length() > MAX_QUEUED) {
                val copy = JSONArray()
                for (i in existing.length() - MAX_QUEUED until existing.length()) {
                    copy.put(existing.get(i))
                }
                copy
            } else {
                existing
            }
            p.edit().putString(key, trimmed.toString()).commit()
        }
    }

    private fun consumeJson(context: Context, key: String): List<JSONObject> {
        synchronized(lock) {
            val p = prefs(context)
            val raw = p.getString(key, null) ?: return emptyList()
            p.edit().remove(key).commit()
            val arr = parseArray(raw)
            val out = ArrayList<JSONObject>(arr.length())
            for (i in 0 until arr.length()) {
                arr.optJSONObject(i)?.let { out.add(it) }
            }
            return out
        }
    }

    private fun parseArray(raw: String?): JSONArray {
        if (raw.isNullOrBlank()) return JSONArray()
        return try {
            JSONArray(raw)
        } catch (_: Exception) {
            JSONArray()
        }
    }

    private fun mapToJson(map: Map<String, Any?>): JSONObject {
        val obj = JSONObject()
        for ((k, v) in map) {
            if (v == null) continue
            if (v is Collection<*>) {
                val arr = JSONArray()
                for (item in v) arr.put(item)
                obj.put(k, arr)
            } else {
                obj.put(k, v)
            }
        }
        return obj
    }

    private fun jsonToMap(obj: JSONObject): Map<String, Any?> {
        val out = LinkedHashMap<String, Any?>()
        val keys = obj.keys()
        while (keys.hasNext()) {
            val key = keys.next()
            val value: Any? = obj.opt(key)
            if (value == null || value == JSONObject.NULL) continue
            if (value is JSONArray) {
                val list = ArrayList<Any?>(value.length())
                for (i in 0 until value.length()) list.add(value.opt(i))
                out[key] = list
            } else {
                out[key] = value
            }
        }
        return out
    }
}
