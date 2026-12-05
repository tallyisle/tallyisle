package com.tallyisle.app

import android.content.Context
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import java.math.BigDecimal
import java.math.RoundingMode
import java.util.Locale
import java.util.concurrent.atomic.AtomicLong
import java.util.regex.Matcher
import java.util.regex.Pattern

/** One raw payment text captured by the notification listener or the accessibility service. */
data class CapturedPaymentEvent(
    val packageName: String,
    val rawText: String,
    val capturedAtMs: Long,
    val channel: String? = null,
    val captureId: String = generateCaptureId(packageName, capturedAtMs),
) {
    fun toMap(): Map<String, Any?> {
        val map = LinkedHashMap<String, Any?>()
        map["packageName"] = packageName
        map["rawText"] = rawText
        map["capturedAtMs"] = capturedAtMs
        map["channel"] = channel
        map["captureId"] = captureId
        return map
    }

    companion object {
        private val seq = AtomicLong(0L)

        fun generateCaptureId(packageName: String, capturedAtMs: Long): String {
            val hashHex = Integer.toUnsignedString(packageName.hashCode(), 16)
            return "cap_${capturedAtMs}_${seq.incrementAndGet()}_$hashHex"
        }
    }
}

/** Lightweight exact-decimal preview extracted on-device for cold-background notifications. */
data class NativeCapturePreview(
    val appName: String,
    val amountFormatted: String?,
    val currencySymbol: String,
    val isIncome: Boolean,
    val merchant: String,
)

/** Selectable category / asset option mirrored from Flutter for the native prompt overlay. */
data class PromptOption(
    val id: Int,
    val name: String,
    val recordType: Int?,
)

/** User-defined offline regex extraction rule mirrored from Dart `CustomRegexExtractRule`. */
data class NativeCustomRegexRule(
    val id: String,
    val name: String,
    val enabled: Boolean = true,
    val sourceFilter: String = "",
    val pattern: String,
    val fixedRecordType: String = "auto",
    val defaultCurrency: String = "CNY",
    val amountGroup: Int? = null,
    val discountGroup: Int? = null,
    val merchantGroup: Int? = null,
    val accountGroup: Int? = null,
    val toAccountGroup: Int? = null,
    val timeGroup: Int? = null,
    val currencyGroup: Int? = null,
    val compiledPattern: Pattern? = null,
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
    val monitoredPackages: Set<String> = AutoBillNativeInbox.DEFAULT_MONITORED_PACKAGES,
    val customRegexRules: List<NativeCustomRegexRule> = emptyList(),
)

/**
 * Process-wide inbox shared by `AutoBillNotificationListenerService` and
 * `AutoBillAccessibilityService` (`SharedPreferences("tallyisle_automation_inbox")`).
 *
 * Responsibilities:
 *  - business switches / prompt mode / monitored package whitelist / category+asset cache pushed from Flutter,
 *  - 4-layer payment recognition heuristic mirrored 1:1 with `lib/domain/rules/auto_map_rules.dart`,
 *  - cross-channel 15 second de-duplication of captured payment texts,
 *  - persistent queues for captured events (with 1-tap `captureId` dismissal), shared payloads and
 *    prompt actions that could not be delivered live to a Flutter engine,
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
    const val LIVE_CAPTURE_ACK_TIMEOUT_MS = 1_200L

    private const val KEY_CAPTURED_EVENTS = "captured_events_json"
    private const val KEY_SHARED_PAYLOADS = "shared_payloads_json"
    private const val KEY_PROMPT_ACTIONS = "prompt_actions_json"
    private const val KEY_ENABLE_NOTIFICATION = "enable_notification_capture"
    private const val KEY_ENABLE_ACCESSIBILITY = "enable_accessibility_capture"
    private const val KEY_PROMPT_MODE = "prompt_mode"
    private const val KEY_CAPTURE_STRICTNESS = "capture_strictness"
    private const val KEY_EXCLUDED_KEYWORDS = "excluded_keywords_json"
    private const val KEY_MONITORED_PACKAGES = "monitored_packages_json"
    private const val KEY_CUSTOM_REGEX_RULES = "custom_regex_rules_json"
    private const val KEY_CATEGORIES = "categories_json"
    private const val KEY_ASSETS = "assets_json"
    private const val MAX_QUEUED = 50
    private const val MAX_EXCLUDED_KEYWORDS = 50
    private const val MAX_EXCLUDED_KEYWORD_LEN = 40
    private const val MAX_CUSTOM_REGEX_RULES = 50
    private const val MAX_CUSTOM_REGEX_PATTERN_LEN = 500
    private const val MAX_CUSTOM_REGEX_INPUT_LEN = 2000

    val PAYMENT_CORE_PACKAGES: Set<String> = setOf(
        "com.tencent.mm",
        "com.eg.android.AlipayGphone",
        "com.unionpay",
        "cn.gov.pbc.dcep",
    )

    val ECOMMERCE_APP_PACKAGES: Set<String> = setOf(
        "com.jingdong.app.mall",
        "com.jd.jrapp",
        "com.sankuai.meituan",
        "com.sankuai.meituan.takeoutnew",
        "com.xunmeng.pinduoduo",
        "com.taobao.taobao",
        "com.ss.android.ugc.aweme",
        "com.ss.android.ugc.aweme.lite",
    )

    val PAYMENT_APP_PACKAGES: Set<String> = PAYMENT_CORE_PACKAGES + ECOMMERCE_APP_PACKAGES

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

    /** Default monitored packages (`支付工具` + `银行客户端` + `系统短信`; excludes `电商与生活娱乐`). */
    val DEFAULT_MONITORED_PACKAGES: Set<String> =
        PAYMENT_CORE_PACKAGES + BANK_APP_PACKAGES + SMS_APP_PACKAGES

    val ALL_SUPPORTED_PACKAGES: Set<String> =
        DEFAULT_MONITORED_PACKAGES + ECOMMERCE_APP_PACKAGES

    val PACKAGE_FRIENDLY_NAMES: Map<String, String> = mapOf(
        "com.tencent.mm" to "微信",
        "com.eg.android.AlipayGphone" to "支付宝",
        "com.unionpay" to "云闪付",
        "cn.gov.pbc.dcep" to "数字人民币",
        "com.jingdong.app.mall" to "京东",
        "com.jd.jrapp" to "京东",
        "com.sankuai.meituan" to "美团",
        "com.sankuai.meituan.takeoutnew" to "美团",
        "com.xunmeng.pinduoduo" to "拼多多",
        "com.taobao.taobao" to "淘宝",
        "com.ss.android.ugc.aweme" to "抖音",
        "com.ss.android.ugc.aweme.lite" to "抖音",
        "com.icbc" to "工商银行",
        "com.chinamworld.main" to "建设银行",
        "com.android.bankabc" to "农业银行",
        "com.chinamworld.bocmbci" to "中国银行",
        "cmb.pb" to "招商银行",
        "com.cmbchina.ccd.pluto.cmbActivity" to "招商银行掌上生活",
        "com.bankcomm.Bankcomm" to "交通银行",
        "com.bankcomm.maidanba" to "交通银行买单吧",
        "com.yitong.mbank.psbc" to "邮储银行",
        "com.ecitic.bank.mobile" to "中信银行",
        "com.citiccard.mobilebank" to "中信银行动卡空间",
        "com.cebbank.mobile.cemb" to "光大银行",
        "cn.com.spdb.mobilebank.per" to "浦发银行",
        "cn.com.cmbc.newmbank" to "民生银行",
        "com.cib.cibmb" to "兴业银行",
        "com.pingan.paces.ccms" to "平安口袋银行",
        "com.cgbchina.xpt" to "广发银行发现精彩",
        "com.zabank.app" to "众安银行",
        "com.android.mms" to "短信",
        "com.google.android.apps.messaging" to "短信",
        "com.samsung.android.messaging" to "短信",
        "com.huawei.message" to "短信",
        "com.hihonor.mms" to "短信",
        "com.oplus.mms" to "短信",
        "com.coloros.mms" to "短信",
        "com.vivo.message" to "短信",
        "com.xiaomi.mms" to "短信",
        "com.miui.mms" to "短信",
    )

    private val OTP_NOISE_REGEX = Regex("""验证码|动态码|校验码""")
    private val TRAILING_LOYALTY_TAIL_REGEX = Regex(
        """[，,。；;！!\s]*(?:点击|立即|去|点此)?领取\s*\d*\s*(?:个|份|笔)?(?:支付宝|微信|支付|会员|消费)?(?:积分|能量|奖励金|立减金)(?:吧)?[。！!>》\s]*$""",
    )
    private val NON_LEDGER_TITLE_REGEX = Regex(
        """^(?:【[^】]{1,12}】)?[^\n\d：:]{0,10}(?:卡包|会员(?!店|商店|超市|卖场)|积分|消费圈|生活号|芭芭农场|农场|蚂蚁森林|蚂蚁庄园|运动|玩赚|福利|权益|(?:积分|金币|京豆|里程|福利|权益|会员|兑换)商城|直播|视频|游戏|蚂蚁保|菜鸟(?!驿站)|客服|安全中心)(?:中心|商城|助手|通知|提醒|号|间|社|官|频道|乐园|大厅)?(?:\s*[：:\-—·|]\s*(?!.*(?:付款成功|支付成功|交易成功|扣款成功|收款到账|退款成功)).*)?$""",
    )
    private val UNPAID_OR_FAILED_REGEX = Regex(
        """待付款|等待付款|等待买家付款|未付款|请尽快支付|请在.{0,12}内(?:完成)?支付|支付失败|付款失败|扣款失败|交易失败|交易关闭|订单已?关闭|订单已?取消|取消支付""",
    )
    private val GENERALIZED_COUPON_FUND_REGEX = Regex(
        """[^\s，,。；;：:“”"''（）()【】]{0,8}(?:优惠券|代金券|消费券|立减券|折扣券|返现券|支付券|还款券|免息券|抵扣券|出行券|打车券|外卖券|话费券|流量券|酒店券|机票券|闪购券|神券|好券|礼券|卡券|券包|立减金(?!额)|体验金|消费金(?!额)|奖励金|福利金|备用金|鼓励金|淘礼金|津贴)""",
    )
    private val INVENTORY_REMINDER_REGEX = Regex(
        """(?:你|您)有(?!一笔\s*(?:人民币|CNY|RMB)?\s*[+-]?\s*[¥￥]?\s*[\d,.]+\s*元的?(?:转账)?(?:支出|消费|付款|扣款|转出|转账|收款|收入|入账|到账|退款|还款))[^\n。！!？?]{0,30}(?:红包(?!入账|到账|收款)|券|立减金(?!额)|体验金|消费金(?!额)|奖励金|福利金|备用金|鼓励金|淘礼金|好礼|礼包|礼金|礼品卡|礼遇|新人礼|专属礼|礼券|福利|权益|免单|津贴|失效|到期|过期|待领|待用|可用(?!余额|额度))""",
    )
    private val MARKETING_PROMO_REGEX = Regex(
        """玩赚中心|活动邀请|任务达标|抽奖|立抽|抽最高|赢最高|最高可?(?:抽|赢|减|领|享|得|借)|瓜分|中奖|您的?奖品|奖品|今晚失效|即将失效|已失效|到期失效|过期失效|即将到期|快到期|即将过期|已过期|无门槛|满\s*\d+(?:\.\d+)?\s*元?\s*(?:可用|使用|可抵|抵扣|立减|起用|减|返|赠|抽|送)|请及时使用|尽快使用|如已使用|请忽略|点我|点击领取|立即领取|免费领|待领取|快去领取|去使用|立即使用|限时抢|秒杀|拼团|0元购|免单机会|定金膨胀|膨胀|签到领|达标可领|积分兑|领券|送您一张|获得.{0,12}(?:券|红包|机会|资格)|消费满\s*\d|仅差\s*\d|低至\s*\d|\d+(?:\.\d+)?\s*折起|到手价|补贴价|降价\s*\d|最高可借|可借额度|授信额度|年化收益|七日年化|昨日收益|万份收益|免费保额|赠险|生意兴隆|财源不断|财源广进|已发货|派送中|已签收|取件码|(?:已到达|到达|放至|送至|存入).{0,10}驿站|待取件|套餐余量|剩余流量|通用流量|(?:\d+(?:\.\d+)?\s*元起)\s*(?:优惠券|代金券|消费券|立减券|折扣券|住|订|飞|游|抢|享)|(?:送您|赠送您?|送你|免费送).{0,12}(?:优惠券|代金券|消费券|立减券|折扣券|出行券|酒店券|机票券|红包)|真划算|限时特惠|拒收请?回复|退订请?回|回\s*[A-Za-z0-9]{1,4}\s*退订|回复\s*[A-Za-z0-9]{1,4}\s*(?:退订|拒收)?$""",
    )
    private val CHECKOUT_COMPLETION_ANCHOR_REGEX = Regex(
        """付款成功|支付成功|成功付款|交易成功|扣款成功|消费成功|收款成功|成功收款|收款到账|二维码收款到账|转账成功|还款成功|提现成功|充值成功|已存入零钱|已收款|已支付|已付款|已全额退款|退款成功""",
    )
    private val POST_CHECKOUT_PROMO_LINE_REGEX = Regex(
        """^(?:(?:恭喜(?:您|你)?[，,\s]*)?(?:本单|本次|支付)?(?:获得|赠送|返|得)[^\n]{0,20}(?:支付券|立减券|优惠券|代金券|消费券|返现券|券|立减金|奖励金|体验金|红包|积分|能量)[^\n]*|(?:立即领取|点击领取|去领取|快去领取|开心收下)[>》！!\s]*)$""",
    )
    private val REPAYMENT_COMPLETED_REGEX = Regex("""还款成功|已自动还款|已还款""")
    private val PERIODIC_SUMMARY_DIGEST_REGEX = Regex(
        """周账单|月账单|月度账单|季度账单|年账单|年度账单|日账单|账单汇总|收款汇总|经营汇总|日汇总|(?:月度|季度|年度|今日|每日|昨日|本周|上周|本月|上月|本季|本年)[^\n，,。；;]{0,8}(?:汇总|总览|概览|统计|报表)|收款分析|经营分析|账单分析|消费分析|收支分析|资产分析|消费周报|消费月报|消费季报|消费年报|收支周报|收支月报|收支季报|收支年报|记账周报|记账月报|收款日报|收款周报|收款月报|经营日报|经营周报|经营月报|查看更多.{0,10}(?:分析|周报|月报|季报|日报|年报|报表|账单|汇总)|(?:近|最近|过去)\s*(?:一?周|七天|7天|半个月|一?个月|30天|一?个?季度|一年).{0,16}(?:月付|二维码|经营|商家|累计|共|总计)?(?:收款|消费|支出|入账|收入|账单)|(?:上周|上月|上季度|本季|本季度|本周|本月|今年|本年|昨日|昨天|今日|今天|月度|季度|年度|每日)[^\n，,。；;]{0,14}(?:(?:二维码|经营|商家|门店)(?:累计|共|合计|总计)?|(?:累计|共|合计|总计))(?:收款|消费|支出|收入|入账|收益|\d+\s*笔)|(?:上周|上月|本周|本月|本季|本季度)(?!\s*\d)[^\n\d，,。；;]{0,10}(?:收款|消费|支出|收入|入账|收益)|(?<!\d)\d{4}年度?(?!\d|\s*\d{1,2}月)[^\n，,。；;]{0,16}(?:累计|共|合计|总计|全年|年度)(?:收款|消费|支出|收入|入账|收益|账单|汇总)|(?:\d{4}年)?(?<!\d)\d{1,2}月(?!\s*(?:\d|[日号]|份?(?:电费|水费|燃气|话费|宽带|物业|房租)))[^\n，,。；;！!？?]{0,16}(?:二维码|经营|商家|个人|门店)?(?:累计|共|合计|总计)?(?:收款(?!到账|成功)|消费|支出|收入|入账|进账|交易(?!成功|提醒)|账单|月报|汇总)""",
    )
    private val CREDIT_BILL_REMINDER_REGEX = Regex(
        """(?:本期|当期|本月|\d{1,2}月)账单.{0,20}(?:应还|最低还款|已出)|月付.{0,8}账单提醒|花呗.{0,8}账单|白条.{0,8}账单|最低还款|距离还款日|最后还款日|到期还款日|还款提醒|账单日提醒""",
    )
    private val WECHAT_OFFICIAL_CHANNEL_REGEX = Regex(
        """微信支付|微信支付凭证|微信收款助手|微信收款商业版|商家收款(?!码)|服务通知|二维码收款(?!码)|收款到账|微信转账|微信红包|收到红包|已存入零钱|已收款|已全额退款|零钱提现|付款金额|收款金额|支付方式|付款方式|收款方|账单详情|交易详情|收款详情|红包详情|退款详情|(?:当前状态|交易状态|商品说明|商户全称|支付时间|到账时间|交易单号)[：:\s]""",
    )
    private val BANK_CHANNEL_HEADER_OR_ACCOUNT_REGEX = Regex(
        """尾号|末四位|账户|卡号|一卡通|储蓄卡|借记卡|信用卡|贷记卡|活期|电子账户|动账通知|动账提醒|交易提醒|消费提醒|扣款通知|扣款提醒|入账通知|入账提醒|还款通知|还款成功|已自动还款|转账成功|支付成功|付款成功|扣款成功|退款成功|已全额退款|账单详情|交易详情|收款详情|退款详情|(?:当前状态|交易状态|交易单号)[：:\s]""",
    )
    private val ECOMMERCE_COMPLETION_REGEX = Regex(
        """支付成功|付款成功|成功付款|交易成功|扣款成功|消费成功|免密支付|自动扣款|月付[^\n]{0,16}(?:成功|扣款|已付|支付)|白条[^\n]{0,16}(?:成功|扣款|已付|支付)|极速付|先用后付[^\n]{0,16}(?:扣款|成功|支付)|退款成功|退款到账|已全额退款|已退款|已原路退回""",
    )
    private val STRICT_VOUCHER_CONTEXT_REGEX = Regex(
        """付款金额|支付金额|实付金额|消费金额|扣款金额|支出金额|收款金额|入账金额|到账金额|退款金额|转账金额|交易金额|微信支付凭证|付款成功|支付成功|成功付款|交易成功|扣款成功|消费成功|自动扣款|免密支付|商家收款(?!码)|收款成功|成功收款|收款到账|二维码收款(?!码)|已收钱|已收款|已存入零钱|已支付|已付款|收到红包|红包入账|红包到账|转账成功|提现成功|提现到账|充值成功|退款成功|退款到账|已全额退款|已退款|已原路退回|原路退回|还款成功|已自动还款|入账成功|到账成功|交易提醒|动账通知|动账提醒|付款方式|支付方式|扣款账户|收款账户|入账账户|收款方|商户名称|商户全称|(?:支付时间|到账时间|交易单号)[：:\s]|(?:[(（](?:微信支付|支付宝|云闪付|银联|京东支付|美团支付|抖音支付)[)）])|(?:(?:HK\$|US\$|[€£])|(?<![A-Za-z])\$|(?:USD|EUR|GBP|HKD|JPY|CAD|AUD|SGD|CHF|KRW|THB|MYR|TWD|MOP)(?![A-Za-z]))[ \t]*[+-]?[ \t]*\d|(?:尾号|末四位|账户|卡号|一卡通|储蓄卡|借记卡|信用卡|贷记卡|活期)[^\n]{0,40}(?:消费(?!满|券|金(?!额)|返)|扣款|支出|支取|付款|支付(?!宝|方式|券)|转出|转入|入账|存入|收款|到账|代发|工资|结息|退款|退回|还款(?!券|日|提醒))""",
        RegexOption.IGNORE_CASE,
    )
    private val BALANCED_PAYMENT_CONTEXT_REGEX = Regex(
        """(?:尾号|末四位|账户|卡号|一卡通|储蓄卡|借记卡|信用卡|活期)[^\n]{0,40}(?:变动|发生额)|(?<!累计|最高|预计|最低|满额|单笔|日均|待还|应还|可借|未还)(?:实付|付款|扣款|支出|支取|转出|收款(?!汇总|分析|日报|周报|月报)|转入|入账|到账|存入|提现|退回|退款|已支付|已付款|已收款|扫码付|自动扣费)""",
    )
    private val WECHAT_CONCISE_ACTION_REGEX = Regex("""微信支付(?:收款|付款)""")
    private val SCRUB_INTERFERENCE_REGEX = Regex(
        """(?:可用余额|账户余额|当前余额|余额|可用额度|信用额度|总额度|额度|保额|保障额度|最低还款额|最低还款金额|最低还款|[^\s，,。；;：:“”"''（）()【】\d]{0,6}(?:优惠券|代金券|消费券|立减券|折扣券|返现券|支付券|还款券|免息券|抵扣券|出行券|打车券|外卖券|话费券|流量券|酒店券|机票券|闪购券|神券|好券|礼券|卡券|券包|立减金(?!额)|体验金|消费金(?!额)|奖励金|福利金|备用金|鼓励金|淘礼金|津贴)(?:抵扣|立减|优惠|减免|直减)?|随机立减|红包抵扣|立减|优惠|消费满|满减|立抽|抽最高|手续费)[：: \t]*(?:人民币|CNY|RMB)?[ \t]*[+-]?[¥￥]?[ \t]*\d[\d,]*(?:\.\d+)?[ \t]*元?""",
    )
    private val SCRUB_SUFFIX_COUPON_REGEX = Regex(
        """[+-]?[ \t]*[¥￥]?[ \t]*\d[\d,]*(?:\.\d+)?[ \t]*(?:元|块)?[ \t]*(?:起|无门槛|专属|大额|闪购|通用)?[ \t]*(?:[^\s，,。；;：:“”"''（）()【】\d]{0,8}(?:券|卡券|券包|立减金(?!额)|体验金|消费金(?!额)|奖励金|福利金|备用金|鼓励金|淘礼金|津贴)|红包(?!入账|到账|收款)|礼包|礼金|好礼|礼券|积分|能量|金币|京豆|淘金币|豆|折(?![算扣])|可用(?!余额|额度)|封顶|保额)""",
    )
    private val SCRUB_BALANCE_ONLY_REGEX = Regex(
        """(?:可用余额|账户余额|当前余额|余额)[：: \t]*(?:人民币|CNY|RMB)?[ \t]*[+-]?[¥￥]?[ \t]*\d[\d,]*(?:\.\d+)?[ \t]*元?""",
    )
    private val EXPLICIT_ACTION_AMOUNT_REGEX = Regex(
        """(?<!累计|最高|预计|最低|满额|单笔|日均|待还|应还|可借|未还)(?:(?:付款|实付|消费(?!满|券|金(?!额)|返)|支付(?!宝|方式|券)|扣款|支出|支取|转出|转入|转账|收款(?!方|人|码)|收到|收入|入账|到账|存入|代发(?:工资)?|工资|结息|充值|还款(?!券|日|提醒)|提现|退回|退款)(?:金额|成功|到账)?(?:[（(][^）)\n]{1,16}[)）])?|交易金额|入账金额|支付金额)[：:\s]*(?:人民币|CNY|RMB|美元|USD|港币|港元|HKD|欧元|EUR|英镑|GBP|日元|JPY)?[ \t]*([+-])?[ \t]*(?:HK\$|US\$|[¥￥$€£])?[ \t]*(?:USD|HKD|EUR|GBP|JPY|CNY|RMB)?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])(?:[ \t]*(?:元|美元|港币|港元|欧元|英镑|日元))?(?![ \t]*元|[ \t]*(?:起|无门槛|专属|大额|闪购|通用)?[ \t]*(?:[^\s，,。；;：:“”"''（）()【】\d]{0,8}(?:券|卡券|券包|立减金(?!额)|体验金|消费金(?!额)|奖励金|福利金|备用金|鼓励金|淘礼金|津贴)|红包(?!入账|到账|收款)|礼包|礼金|好礼|礼券|积分|能量|金币|京豆|淘金币|豆|折(?![算扣])|可用(?!余额|额度)|封顶|保额)|起(?!点))""",
        RegexOption.IGNORE_CASE,
    )
    private val FOREIGN_CURRENCY_AMOUNT_REGEX = Regex(
        """([+-])?[ \t]*(?:HK\$|US\$|[€£]|(?<![A-Za-z])\$|(?:USD|HKD|EUR|GBP|JPY|CAD|AUD|SGD|CHF|KRW|THB|MYR|TWD|MOP)(?![A-Za-z]))[ \t]*([+-])?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])""",
        RegexOption.IGNORE_CASE,
    )
    private val AMOUNT_BEFORE_ACTION_REGEX = Regex(
        """(?:有一笔|发生一笔|完成一笔|新增一笔)\s*(?:人民币|CNY|RMB|美元|USD|港币|港元|HKD|欧元|EUR|英镑|GBP|日元|JPY)?\s*([+-])?\s*(?:HK\$|US\$|[¥￥$€£])?\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])\s*(?:元|美元|港币|港元|欧元|英镑|日元)的?(?:转账)?(?:支出|消费|付款|扣款|转出|转账|收款(?!方|人|码)|收入|入账|到账|退款|还款)""",
        RegexOption.IGNORE_CASE,
    )
    private val AMOUNT_AFTER_SYMBOL = Regex(
        """(?:([+-])[ \t]*[¥￥]|[¥￥][ \t]*([+-])?)[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])""",
    )
    private val SIGNED_DECIMAL_AMOUNT_REGEX = Regex(
        """([+-])[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{2})(?![\d.])""",
    )
    private val AMOUNT_BEFORE_YUAN = Regex(
        """((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])[ \t]*(?:元|美元|港币|港元|欧元|英镑|日元)(?!起(?!点))""",
    )
    private val STRICT_STANDALONE_LINE_REGEX = Regex(
        """^(?:([+-])[ \t]*[¥￥]?|[¥￥][ \t]*([+-])?)[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{1,2})(?![\d.])[ \t]*元?$|^([+-])?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{1,2})(?![\d.])[ \t]*元$""",
    )
    private val RELAXED_STANDALONE_LINE_REGEX = Regex(
        """^(?:([+-])[ \t]*[¥￥]?|[¥￥][ \t]*([+-])?)?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)\.\d{1,2})(?![\d.])[ \t]*元?$""",
    )

    private val REFUND_CUE_REGEX = Regex(
        """退款成功|退款到账|已全额退款|已退款|退货退款|已原路退回|原路退回|款项已?退回|已退回|退回(?:至|到|零钱|账户|卡|原支付)|退款.{0,12}(?:到账|退回|原路)""",
    )
    private val TRANSFER_CUE_REGEX = Regex(
        """信用卡还款|零钱提现|提现到|提现至|转入余额宝|转入零钱通|向.{1,20}转账.*转入|储蓄卡向.*转账""",
    )
    private val INCOME_AMOUNT_BEFORE_CUE_REGEX = Regex(
        """(?:元|美元|港币|港元|欧元|英镑|日元)的?(?:转账)?(?:收款(?!方|人|码)|收入|入账|到账|退款)""",
    )
    private val EXPENSE_AMOUNT_BEFORE_CUE_REGEX = Regex(
        """(?:元|美元|港币|港元|欧元|英镑|日元)的?(?:支出|消费|付款|扣款|转出|支付)""",
    )
    private val EXPLICIT_EXPENSE_COMPLETION_REGEX = Regex(
        """付款成功|支付成功|成功付款|消费成功|扣款成功|已支付|已付款""",
    )
    private val EXPLICIT_INCOMING_NOTICE_REGEX = Regex(
        """商家收款(?!码)|二维码收款(?!码)|收款到账|收款成功|成功收款|已收款|已收钱|已存入零钱|收到红包|红包入账|红包到账|转入(?!余额宝|零钱通)""",
    )
    private val INCOME_CUE_REGEX = Regex(
        """收款(?!方|人|码)|收到|转入(?!余额宝|零钱通)|已存入零钱|已收款|已收钱|收入|代发(?:工资)?|工资|奖金|退款到账|收益|红包入账|红包到账|入账""",
    )
    private val PAYEE_FIELD_REGEX = Regex("""(?:收款方|收款人|商户名称|商户全称|商户)[：:\s]""")
    private val ACCOUNT_FIELD_REGEX = Regex(
        """(?:支付方式|付款方式|扣款账户|交易方式|收款账户|入账账户|提现到|提现至)[：:\s]*([^\n，,。；;]+)""",
    )
    private val CARD_TAIL_REGEX = Regex("""([^\s，,。；;：:]{0,12}(?:尾号|末四位)(?:为|是)?\s*\d{4})""")
    private val BANK_NAME_REGEX = Regex(
        """(招商银行|工商银行|建设银行|农业银行|中国银行|交通银行|邮储银行|中信银行|光大银行|浦发银行|民生银行|兴业银行|平安银行|华夏银行|广发银行|北京银行|上海银行|宁波银行|江苏银行|浙商银行|招行|工行|建行|农行|中行|交行|邮储|余额宝|零钱通|花呗|白条)""",
    )
    private val EXPLICIT_MERCHANT_REGEX = Regex(
        """(?:收款方|商户名称|商户全称|商户|商品说明|交易对象|摘要)[：:\s]+([^\n，,。；;]+)""",
    )
    private val SMS_AT_MERCHANT_REGEX = Regex(
        """(?:(?<!正)在|于(?:\d{1,2}月)?\d{1,2}日(?:\s*\d{1,2}(?::|时)\d{1,2}分?)?在)([^\n，,。；;]{2,24}?)(?:消费|支付|扣款)""",
    )
    private val TRANSFER_TARGET_REGEX = Regex("""向(?!您)([^\n，,。；;0-9]{1,16})转账""")
    private val BRACKET_HEADER_REGEX = Regex("""^【[^】]+】""")
    private val PURE_AMOUNT_LINE_REGEX = Regex(
        """^(?:[+-]?\s*(?:HK\$|US\$|[¥￥$€£])?\s*[+-]?\s*|(?:USD|HKD|EUR|GBP|JPY)\s+)\d[\d,]*(?:\.\d+)?\s*(?:元|美元|港币|港元|欧元|英镑|日元)?$""",
        RegexOption.IGNORE_CASE,
    )
    private val METADATA_LINE_PREFIX_REGEX = Regex(
        """^(?:支付方式|付款方式|扣款账户|交易方式|收款账户|入账账户|收单机构|清算机构|服务商|商品(?!说明\s*[：:]\s*\S)|商品名称|商品详情|交易时间|支付时间|创建时间|到账时间|订单号|交易单号|商户单号|流水号|凭证号|当前状态|交易状态|账单分类|备注|转账备注|收款方备注|可用余额|账户余额|当前余额|余额|优惠|立减|随机立减|红包抵扣)""",
    )
    private val GENERIC_NARRATIVE_LINE_REGEX = Regex(
        """^(?:你|您)?(?:刚)?(?:有一笔|发生一笔|完成一笔|新增一笔).*的?(?:支出|消费|付款|扣款|转出|收款|收入|入账|到账|退款).*$""",
    )
    private val CARD_HEADER_LINE_REGEX = Regex(
        """^(?:尊敬的[^，,：:]*[，,：:\s]*)?(?:您的?|本行)?(?:尾号|末四位|账户|卡号|借记卡|储蓄卡|信用卡|银行卡|活期账户|电子账户)""",
    )
    private val CARD_ACTION_LINE_REGEX = Regex(
        """(?:尾号|末四位|借记卡|储蓄卡|信用卡|银行卡).*(?:消费|付款|支付|扣款|支出|转出|转账|收款|收到|收入|入账|到账|存入|还款|提现|退回|退款)""",
    )
    private val INLINE_AMOUNT_TOKEN_REGEX = Regex(
        """(?:人民币|CNY|RMB)?\s*[+-]?\s*(?:[¥￥]\s*\d[\d,]*(?:\.\d+)?\s*元?|\d[\d,]*(?:\.\d+)?\s*元)""",
    )
    private val EDGE_GENERIC_PHRASE_REGEX = Regex(
        """^(?:[\s：:，,。；;·\-—]|微信支付|微信|支付宝通知|支付宝|云闪付通知|云闪付|抖音支付|数字人民币|支付助手|二维码收款到账|收款到账|付款成功|支付成功|交易成功|扣款成功|收款成功|退款成功|还款成功|已自动还款|已还款|已原路退回|原路退回|付款金额|实付金额|消费金额|订单金额|交易金额|入账金额|支付金额|付款|实付|消费|支付|收款|扣款|入账|到账)+|(?:[\s：:，,。；;·\-—]|微信支付|微信|支付宝通知|支付宝|云闪付通知|云闪付|抖音支付|数字人民币|支付助手|二维码收款到账|收款到账|付款成功|支付成功|交易成功|扣款成功|收款成功|退款成功|还款成功|已自动还款|已还款|已原路退回|原路退回|付款金额|实付金额|消费金额|订单金额|交易金额|入账金额|支付金额|付款|实付|消费|支付|收款|扣款|入账|到账)+$""",
    )
    private val COMPOUND_MODULE_STATUS_REGEX = Regex(
        """^(?:支付助手|微信支付|微信|支付宝通知|支付宝|云闪付通知|云闪付|数字人民币|抖音支付|京东支付|美团支付|玩赚中心|消息通知|消息中心|交易提醒|动账通知|动账提醒|消费提醒|消费通知|付款通知|付款提醒|收款通知|收款提醒|服务通知|服务提醒|账户通知|账户变动提醒|账单提醒|还款提醒|入账通知|扣款通知|转账通知|退款通知)\s*[：:\-—·|]\s*(?:付款成功|支付成功|交易成功|扣款成功|消费成功|收款成功|收款到账|二维码收款到账|转账成功|退款成功|还款成功|充值成功|提现成功|入账成功|到账成功|已支付|已付款|已收款|消费提醒|动账提醒|动账通知|交易提醒|付款通知|收款通知|还款提醒|账单提醒|活动邀请|任务达标提醒|消息通知)$""",
    )

    private val GENERIC_MERCHANT_NOISE_TOKENS: Set<String> = setOf(
        "微信支付", "微信", "微信红包", "微信转账", "微信卡包", "微信会员", "微信运动", "微信游戏", "视频号",
        "支付宝", "支付宝通知", "支付宝卡包", "支付宝会员", "支付宝积分", "支付宝运动", "支付宝生活号",
        "卡包", "消费圈", "生活号", "芭芭农场", "蚂蚁森林", "蚂蚁庄园", "蚂蚁保", "菜鸟",
        "会员中心", "积分商城", "福利中心", "权益中心", "客服中心", "安全中心",
        "云闪付", "云闪付通知", "数字人民币", "抖音支付", "抖音月付", "京东支付", "美团支付", "多多支付",
        "自动识别", "短信", "支付助手", "玩赚中心", "消息通知", "消息中心", "交易提醒", "动账通知", "动账提醒",
        "消费提醒", "消费通知", "付款通知", "付款提醒", "收款通知", "收款提醒", "服务通知", "服务提醒",
        "账户通知", "账户变动提醒", "账单详情", "交易详情", "收款详情", "红包详情", "退款详情",
        "账单提醒", "还款提醒", "账单日提醒",
        "入账通知", "入账提醒", "扣款通知", "扣款提醒", "转账通知", "退款通知", "活动邀请", "任务达标提醒",
        "支付成功", "交易成功", "付款成功", "扣款成功", "消费成功", "收款成功", "转账成功", "退款成功",
        "还款成功", "充值成功", "提现成功", "入账成功", "到账成功", "已支付", "已付款", "已收款",
        "已收钱", "已存入零钱", "已全额退款", "商家收款", "二维码收款到账", "收款到账",
        "收单机构", "清算机构", "服务商", "商品", "商户全称", "商户名称", "商品说明", "支付说明",
    )

    @Volatile
    private var lastKnownStrictness: String = STRICTNESS_STRICT

    @Volatile
    private var lastKnownExcludedKeywords: List<String> = emptyList()

    @Volatile
    private var lastKnownCustomRegexRules: List<NativeCustomRegexRule> = emptyList()

    private class CachedConfigSnapshot(
        val enableNotification: Boolean,
        val enableAccessibility: Boolean,
        val promptMode: String,
        val strictnessRaw: String?,
        val excludedRaw: String?,
        val monitoredRaw: String?,
        val customRegexRaw: String?,
        val categoriesRaw: String?,
        val assetsRaw: String?,
        val config: AutoBillNativeConfig,
    )

    private var cachedConfigSnapshot: CachedConfigSnapshot? = null

    /**
     * Live foreground capture dispatcher, non-null only while [AutomationBridge] is attached.
     * Receives `(appContext, event, timeoutMs)` and returns `true` when asynchronous live delivery
     * + timeout tracking has been started on the main thread.
     */
    @Volatile
    internal var liveCaptureDispatcher: ((Context, CapturedPaymentEvent, Long) -> Boolean)? = null

    @Volatile
    private var mainActivityInForeground: Boolean = false

    fun setMainActivityInForeground(inForeground: Boolean) {
        mainActivityInForeground = inForeground
    }

    fun isMainActivityInForeground(): Boolean = mainActivityInForeground

    @Volatile
    internal var sharedListener: ((Map<String, Any?>) -> Boolean)? = null

    @Volatile
    internal var actionListener: ((Map<String, Any?>) -> Boolean)? = null

    private val lock = Any()

    private class InFlightCaptureState(
        var suppressFallback: Boolean,
    )

    private val inFlightCaptures = LinkedHashMap<String, InFlightCaptureState>()

    private class Fingerprint(
        val packageName: String,
        val appName: String,
        val amounts: MutableSet<String>,
        var netAmount: String?,
        var grossAmount: String?,
        var discountAmount: String?,
        val isIncome: Boolean,
        var merchant: String,
        var accountHint: String?,
        var rawText: String,
        val seenTextKeys: MutableSet<String>,
        var channel: String?,
        var captureId: String,
        var seenAtMs: Long,
    )

    private val recentFingerprints = ArrayList<Fingerprint>()

    private fun prefs(context: Context): SharedPreferences =
        (context.applicationContext ?: context).getSharedPreferences(
            PREFS_NAME,
            Context.MODE_PRIVATE,
        )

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

    private fun normalizeMonitoredPackages(raw: Iterable<String?>): Set<String> {
        val out = LinkedHashSet<String>()
        for (item in raw) {
            val pkg = item?.trim().orEmpty()
            if (pkg.isNotEmpty() && pkg in ALL_SUPPORTED_PACKAGES) {
                out.add(pkg)
            }
        }
        return out
    }

    private fun stringsToJson(items: Iterable<String>): JSONArray {
        val arr = JSONArray()
        for (item in items) arr.put(item)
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

    private fun monitoredPackagesFromJson(raw: String?): Set<String> {
        if (raw == null) return DEFAULT_MONITORED_PACKAGES
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return DEFAULT_MONITORED_PACKAGES
        return try {
            val arr = JSONArray(trimmed)
            val items = ArrayList<String?>(arr.length())
            for (i in 0 until arr.length()) {
                val v = arr.opt(i)
                if (v != null && v != JSONObject.NULL) {
                    items.add(v.toString())
                }
            }
            normalizeMonitoredPackages(items)
        } catch (_: Exception) {
            DEFAULT_MONITORED_PACKAGES
        }
    }

    private fun optGroupIdx(raw: Any?): Int? {
        val v = when (raw) {
            is Number -> raw.toInt()
            is String -> raw.trim().toIntOrNull()
            else -> null
        }
        return if (v != null && v in 1..99) v else null
    }

    private class RegexGroupFrame(
        val isLookbehind: Boolean,
        val isCapturing: Boolean,
    ) {
        var hasInnerQuantifier: Boolean = false
        var branchCount: Int = 1
        val branchFirstTokens: HashSet<String> = HashSet()
        var currentBranchNeedsFirstToken: Boolean = true
        var hasAmbiguousBranchOverlap: Boolean = false
    }

    private fun isAsciiHexChar(c: Char): Boolean =
        (c in '0'..'9') || (c in 'A'..'F') || (c in 'a'..'f')

    private fun isAsciiDigitChar(c: Char): Boolean = c in '0'..'9'

    private fun isAsciiLetterChar(c: Char): Boolean = (c in 'A'..'Z') || (c in 'a'..'z')

    private fun isRegexSpaceChar(c: Char): Boolean {
        val cu = c.code
        return cu == 0x20 ||
            (cu in 0x09..0x0D) ||
            cu == 0xA0 ||
            cu == 0x1680 ||
            (cu in 0x2000..0x200A) ||
            cu == 0x2028 ||
            cu == 0x2029 ||
            cu == 0x202F ||
            cu == 0x205F ||
            cu == 0x3000 ||
            cu == 0xFEFF
    }

    /**
     * Mirrors Dart `inspectCustomRegexSafetyAndDialect` 1:1 so dangerous nested variable-length
     * quantifiers (`(a+)+`, `(?:aa?)+`, `(?:\d\d?)+`), backreferences, >4 unbounded wildcards,
     * variable-length lookbehinds, and JS/ICU-divergent escapes are rejected identically (`P0-1`, `P1-4`).
     */
    internal fun isSafeCustomRegexPattern(pattern: String): Boolean {
        val n = pattern.length
        if (n == 0 || n > MAX_CUSTOM_REGEX_PATTERN_LEN) return false
        val stack = ArrayList<RegexGroupFrame>()
        var capturingGroupCount = 0
        var unboundedWildcardCount = 0
        var lastAtomWasUnboundedWildcard = false
        var lastAtomWasQuantifiable = false
        var lastClosedGroupHadInnerQuantifier = false
        var lastClosedGroupHadBranchOverlap = false
        var lastClosedGroupJustEnded = false
        var lastTokenWasWildcardDotOrAll = false
        var prevUnboundedToken = ""
        var currentAtomToken = ""
        var consecutiveUnboundedCount = 0
        var groupEndedWithUnquantifiedAtom = false

        fun areDisjointSpacePair(a: String, b: String): Boolean =
            (a == "\\s" && (b == "\\S" || b == "\\d" || b == "\\w" || b.startsWith("lit:"))) ||
                (b == "\\s" && (a == "\\S" || a == "\\d" || a == "\\w" || a.startsWith("lit:")))

        fun resetUnboundedChainIfPreviousAtomUnquantified() {
            if (lastAtomWasQuantifiable &&
                (!lastClosedGroupJustEnded || groupEndedWithUnquantifiedAtom)
            ) {
                prevUnboundedToken = ""
                consecutiveUnboundedCount = 0
            }
            groupEndedWithUnquantifiedAtom = false
        }

        fun recordBranchStart(tokenKey: String) {
            val top = stack.lastOrNull() ?: return
            if (!top.currentBranchNeedsFirstToken) return
            top.currentBranchNeedsFirstToken = false
            if (top.branchFirstTokens.isNotEmpty() &&
                (tokenKey == "*" || "*" in top.branchFirstTokens || tokenKey in top.branchFirstTokens)
            ) {
                top.hasAmbiguousBranchOverlap = true
            }
            top.branchFirstTokens.add(tokenKey)
        }

        var i = 0
        while (i < n) {
            val ch = pattern[i]
            if (ch == '\\') {
                if (i + 1 >= n) return false
                val next = pattern[i + 1]
                if (isAsciiDigitChar(next)) return false
                if (next == 'k') return false
                if (next == 'A' || next == 'Z' || next == 'z' || next == 'G') return false
                if (next == 'x') {
                    if (i + 3 >= n ||
                        !isAsciiHexChar(pattern[i + 2]) ||
                        !isAsciiHexChar(pattern[i + 3])
                    ) {
                        return false
                    }
                    resetUnboundedChainIfPreviousAtomUnquantified()
                    val decodedChar = pattern.substring(i + 2, i + 4).toInt(16).toChar()
                    recordBranchStart(decodedChar.toString())
                    currentAtomToken = if (isRegexSpaceChar(decodedChar)) "\\s" else "lit:$decodedChar"
                    lastAtomWasQuantifiable = true
                    lastClosedGroupJustEnded = false
                    lastTokenWasWildcardDotOrAll = false
                    if (!isRegexSpaceChar(decodedChar)) {
                        lastAtomWasUnboundedWildcard = false
                    }
                    i += 4
                    continue
                }
                if (next == 'u') {
                    if (i + 5 >= n ||
                        !isAsciiHexChar(pattern[i + 2]) ||
                        !isAsciiHexChar(pattern[i + 3]) ||
                        !isAsciiHexChar(pattern[i + 4]) ||
                        !isAsciiHexChar(pattern[i + 5])
                    ) {
                        return false
                    }
                    resetUnboundedChainIfPreviousAtomUnquantified()
                    val decodedChar = pattern.substring(i + 2, i + 6).toInt(16).toChar()
                    recordBranchStart(decodedChar.toString())
                    currentAtomToken = if (isRegexSpaceChar(decodedChar)) "\\s" else "lit:$decodedChar"
                    lastAtomWasQuantifiable = true
                    lastClosedGroupJustEnded = false
                    lastTokenWasWildcardDotOrAll = false
                    if (!isRegexSpaceChar(decodedChar)) {
                        lastAtomWasUnboundedWildcard = false
                    }
                    i += 6
                    continue
                }
                if (next == 'b' || next == 'B') {
                    resetUnboundedChainIfPreviousAtomUnquantified()
                    lastAtomWasQuantifiable = false
                    lastClosedGroupJustEnded = false
                    lastTokenWasWildcardDotOrAll = false
                    i += 2
                    continue
                }
                if (isAsciiLetterChar(next) && next !in "dDwWsSnrtf") return false
                resetUnboundedChainIfPreviousAtomUnquantified()
                val isBroadClass = next in "dDwWsS"
                val decodedEsc = when (next) {
                    'n' -> '\n'
                    'r' -> '\r'
                    't' -> '\t'
                    'f' -> '\u000C'
                    else -> next
                }
                recordBranchStart(if (isBroadClass) "*" else decodedEsc.toString())
                currentAtomToken = if (isBroadClass) {
                    "\\$next"
                } else if (isRegexSpaceChar(decodedEsc)) {
                    "\\s"
                } else {
                    "lit:$decodedEsc"
                }
                lastAtomWasQuantifiable = true
                lastClosedGroupJustEnded = false
                lastTokenWasWildcardDotOrAll = next == 'D' || next == 'W' || next == 'S'
                if (!lastTokenWasWildcardDotOrAll && next !in "snrtf") {
                    lastAtomWasUnboundedWildcard = false
                }
                i += 2
                continue
            }
            if (ch == '[') {
                resetUnboundedChainIfPreviousAtomUnquantified()
                var j = i + 1
                var negated = false
                if (j < n && pattern[j] == '^') {
                    negated = true
                    j++
                }
                if (j < n && pattern[j] == ']') return false
                val startBody = j
                var closed = false
                var sawLowerS = false
                var sawUpperS = false
                var sawLowerD = false
                var sawUpperD = false
                var sawLowerW = false
                var sawUpperW = false
                while (j < n) {
                    val c = pattern[j]
                    if (c == '\\') {
                        if (j + 1 >= n) return false
                        val esc = pattern[j + 1]
                        if (esc == 'x') {
                            if (j + 3 >= n ||
                                !isAsciiHexChar(pattern[j + 2]) ||
                                !isAsciiHexChar(pattern[j + 3])
                            ) {
                                return false
                            }
                            j += 4
                            continue
                        }
                        if (esc == 'u') {
                            if (j + 5 >= n ||
                                !isAsciiHexChar(pattern[j + 2]) ||
                                !isAsciiHexChar(pattern[j + 3]) ||
                                !isAsciiHexChar(pattern[j + 4]) ||
                                !isAsciiHexChar(pattern[j + 5])
                            ) {
                                return false
                            }
                            j += 6
                            continue
                        }
                        if (isAsciiDigitChar(esc) ||
                            (isAsciiLetterChar(esc) && esc !in "dDwWsSnrtf")
                        ) {
                            return false
                        }
                        if (esc == 's') sawLowerS = true
                        if (esc == 'S') sawUpperS = true
                        if (esc == 'd') sawLowerD = true
                        if (esc == 'D') sawUpperD = true
                        if (esc == 'w') sawLowerW = true
                        if (esc == 'W') sawUpperW = true
                        j += 2
                        continue
                    }
                    if (c == '[') return false
                    if ((c == '&' && j + 1 < n && pattern[j + 1] == '&') ||
                        (c == '-' && j + 1 < n && pattern[j + 1] == '-') ||
                        (c == '~' && j + 1 < n && pattern[j + 1] == '~')
                    ) {
                        return false
                    }
                    if (c == ']') {
                        closed = true
                        break
                    }
                    j++
                }
                if (!closed || j == startBody) return false
                val isAllChars = (sawLowerS && sawUpperS) ||
                    (sawLowerD && sawUpperD) ||
                    (sawLowerW && sawUpperW)
                recordBranchStart("*")
                currentAtomToken = "cls:${pattern.substring(i, j + 1)}"
                lastAtomWasQuantifiable = true
                lastClosedGroupJustEnded = false
                lastTokenWasWildcardDotOrAll = isAllChars || negated
                if (!lastTokenWasWildcardDotOrAll) {
                    lastAtomWasUnboundedWildcard = false
                }
                i = j + 1
                continue
            }
            if (ch == '(') {
                resetUnboundedChainIfPreviousAtomUnquantified()
                var isLookbehind = false
                var isCapturing = true
                var j = i + 1
                if (j < n && pattern[j] == '?') {
                    isCapturing = false
                    j++
                    if (j >= n) return false
                    when (pattern[j]) {
                        ':', '=', '!' -> {
                            j++
                        }
                        '<' -> {
                            j++
                            if (j >= n) return false
                            if (pattern[j] == '=' || pattern[j] == '!') {
                                isLookbehind = true
                                j++
                            } else {
                                val closeAngle = pattern.indexOf('>', j)
                                if (closeAngle < 0) return false
                                val gName = pattern.substring(j, closeAngle)
                                if (!Regex("^[A-Za-z][A-Za-z0-9]*$").matches(gName)) return false
                                isCapturing = true
                                j = closeAngle + 1
                            }
                        }
                        else -> return false
                    }
                }
                if (isCapturing) capturingGroupCount++
                val parentLookbehind = stack.lastOrNull()?.isLookbehind == true
                recordBranchStart("*")
                stack.add(RegexGroupFrame(isLookbehind || parentLookbehind, isCapturing))
                lastAtomWasQuantifiable = false
                lastClosedGroupJustEnded = false
                lastTokenWasWildcardDotOrAll = false
                i = j
                continue
            }
            if (ch == ')') {
                if (stack.isEmpty()) return false
                val closed = stack.removeAt(stack.lastIndex)
                if (closed.branchCount > 1 && closed.currentBranchNeedsFirstToken) {
                    closed.hasInnerQuantifier = true
                    closed.hasAmbiguousBranchOverlap = true
                }
                if (stack.isNotEmpty()) {
                    if (closed.hasInnerQuantifier) {
                        stack.last().hasInnerQuantifier = true
                    }
                    if (closed.hasAmbiguousBranchOverlap) {
                        stack.last().hasAmbiguousBranchOverlap = true
                    }
                }
                val innerEndedUnquantified = lastAtomWasQuantifiable &&
                    (!lastClosedGroupJustEnded || groupEndedWithUnquantifiedAtom)
                groupEndedWithUnquantifiedAtom = innerEndedUnquantified
                lastAtomWasQuantifiable = true
                currentAtomToken = "grp"
                lastClosedGroupHadInnerQuantifier = closed.hasInnerQuantifier
                lastClosedGroupHadBranchOverlap = closed.hasAmbiguousBranchOverlap
                lastClosedGroupJustEnded = true
                lastTokenWasWildcardDotOrAll = false
                i++
                continue
            }
            if (ch == '|') {
                stack.lastOrNull()?.let {
                    if (it.currentBranchNeedsFirstToken) {
                        it.hasInnerQuantifier = true
                        it.hasAmbiguousBranchOverlap = true
                    }
                    it.branchCount++
                    it.currentBranchNeedsFirstToken = true
                }
                prevUnboundedToken = ""
                consecutiveUnboundedCount = 0
                groupEndedWithUnquantifiedAtom = false
                lastAtomWasQuantifiable = false
                lastClosedGroupJustEnded = false
                lastTokenWasWildcardDotOrAll = false
                lastAtomWasUnboundedWildcard = false
                i++
                continue
            }
            if (ch == '*' || ch == '+' || ch == '?' || ch == '{') {
                val repeatsMultiple: Boolean
                val isUnbounded: Boolean
                val isVariableLength: Boolean
                var nextIdx = i + 1
                if (ch == '{') {
                    val m = Regex("""^\{(\d+)(?:,(\d*))?\}""").find(pattern.substring(i)) ?: return false
                    if (!lastAtomWasQuantifiable) return false
                    val minVal = m.groupValues[1].toIntOrNull() ?: return false
                    if (minVal > 200) return false
                    val hasComma = m.value.contains(',')
                    val maxStr = m.groupValues.getOrNull(2).orEmpty()
                    if (!hasComma) {
                        repeatsMultiple = minVal >= 2
                        isUnbounded = false
                        isVariableLength = false
                    } else if (maxStr.isEmpty()) {
                        repeatsMultiple = true
                        isUnbounded = true
                        isVariableLength = true
                    } else {
                        val maxVal = maxStr.toIntOrNull() ?: return false
                        if (maxVal > 200 || maxVal < minVal) return false
                        repeatsMultiple = maxVal >= 2
                        isUnbounded = false
                        isVariableLength = minVal != maxVal
                    }
                    nextIdx = i + m.value.length
                } else {
                    if (!lastAtomWasQuantifiable) return false
                    repeatsMultiple = ch == '*' || ch == '+'
                    isUnbounded = ch == '*' || ch == '+'
                    isVariableLength = true
                }
                if (nextIdx < n) {
                    if (pattern[nextIdx] == '?') {
                        nextIdx++
                    } else if (pattern[nextIdx] == '+' || pattern[nextIdx] == '*') {
                        return false
                    }
                }
                if (stack.lastOrNull()?.isLookbehind == true && isVariableLength) return false
                if (lastClosedGroupJustEnded && repeatsMultiple) {
                    if (lastClosedGroupHadInnerQuantifier || lastClosedGroupHadBranchOverlap) return false
                }
                if (isVariableLength) {
                    stack.lastOrNull()?.hasInnerQuantifier = true
                }
                if (isUnbounded) {
                    if (prevUnboundedToken.isNotEmpty() && prevUnboundedToken == currentAtomToken) {
                        return false
                    }
                    if (prevUnboundedToken.isNotEmpty() &&
                        !areDisjointSpacePair(prevUnboundedToken, currentAtomToken)
                    ) {
                        consecutiveUnboundedCount++
                        if (consecutiveUnboundedCount > 3) return false
                    } else {
                        consecutiveUnboundedCount = 1
                    }
                    prevUnboundedToken = currentAtomToken
                } else {
                    prevUnboundedToken = ""
                    consecutiveUnboundedCount = 0
                }
                if (lastTokenWasWildcardDotOrAll) {
                    if (isUnbounded) {
                        if (lastAtomWasUnboundedWildcard) return false
                        unboundedWildcardCount++
                        if (unboundedWildcardCount > 4) return false
                        lastAtomWasUnboundedWildcard = true
                    } else {
                        lastAtomWasUnboundedWildcard = false
                    }
                }
                groupEndedWithUnquantifiedAtom = false
                lastAtomWasQuantifiable = false
                lastClosedGroupJustEnded = false
                lastTokenWasWildcardDotOrAll = false
                i = nextIdx
                continue
            }
            if (ch == '}') return false
            if (ch == '^' || ch == '$') {
                resetUnboundedChainIfPreviousAtomUnquantified()
                lastAtomWasQuantifiable = false
                lastClosedGroupJustEnded = false
                lastTokenWasWildcardDotOrAll = false
                i++
                continue
            }
            if (ch == '.') {
                resetUnboundedChainIfPreviousAtomUnquantified()
                recordBranchStart("*")
                currentAtomToken = "."
                lastAtomWasQuantifiable = true
                lastClosedGroupJustEnded = false
                lastTokenWasWildcardDotOrAll = true
                i++
                continue
            }
            resetUnboundedChainIfPreviousAtomUnquantified()
            recordBranchStart(ch.toString())
            currentAtomToken = if (isRegexSpaceChar(ch)) "\\s" else "lit:$ch"
            lastAtomWasQuantifiable = true
            lastClosedGroupJustEnded = false
            lastTokenWasWildcardDotOrAll = false
            if (!isRegexSpaceChar(ch)) lastAtomWasUnboundedWildcard = false
            i++
        }
        return stack.isEmpty() && capturingGroupCount > 0
    }

    internal fun normalizeCustomRegexRules(raw: List<Map<*, *>>): List<NativeCustomRegexRule> {
        val out = ArrayList<NativeCustomRegexRule>()
        val seen = HashSet<String>()
        var idx = 1
        for (item in raw) {
            val pattern = (item["pattern"] as? String)?.trim().orEmpty()
            if (!isSafeCustomRegexPattern(pattern)) continue
            val compiled = try {
                val p = Pattern.compile(pattern, Pattern.MULTILINE)
                val emptyMatcher = p.matcher("")
                if (emptyMatcher.find() && emptyMatcher.start() == emptyMatcher.end()) {
                    null
                } else {
                    p
                }
            } catch (_: Throwable) {
                null
            } ?: continue
            val id = (item["id"] as? String)?.trim().takeUnless { it.isNullOrEmpty() }
                ?: "regex_${idx++}"
            if (!seen.add(id)) continue
            val name = (item["name"] as? String)?.trim().takeUnless { it.isNullOrEmpty() }
                ?: "自定义规则 ${out.size + 1}"
            val enabled = item["enabled"] != false && item["enabled"] != 0
            val sourceFilter = (item["sourceFilter"] as? String)?.trim().orEmpty()
            val fixedTypeRaw = (item["fixedRecordType"] as? String)?.trim()?.lowercase(Locale.ROOT).orEmpty()
            val fixedType = if (fixedTypeRaw in setOf("auto", "expense", "income", "transfer")) {
                fixedTypeRaw
            } else {
                "auto"
            }
            val currRaw = (item["defaultCurrency"] as? String)?.trim()?.uppercase(Locale.ROOT).orEmpty()
            val defaultCurr = if (currRaw.length == 3 && currRaw.all { it in 'A'..'Z' }) currRaw else "CNY"
            out.add(
                NativeCustomRegexRule(
                    id = id,
                    name = name,
                    enabled = enabled,
                    sourceFilter = sourceFilter,
                    pattern = pattern,
                    fixedRecordType = fixedType,
                    defaultCurrency = defaultCurr,
                    amountGroup = optGroupIdx(item["amountGroup"]),
                    discountGroup = optGroupIdx(item["discountGroup"]),
                    merchantGroup = optGroupIdx(item["merchantGroup"]),
                    accountGroup = optGroupIdx(item["accountGroup"]),
                    toAccountGroup = optGroupIdx(item["toAccountGroup"]),
                    timeGroup = optGroupIdx(item["timeGroup"]),
                    currencyGroup = optGroupIdx(item["currencyGroup"]),
                    compiledPattern = compiled,
                ),
            )
            if (out.size >= MAX_CUSTOM_REGEX_RULES) break
        }
        return out
    }

    private fun customRegexRulesToJson(rules: List<NativeCustomRegexRule>): JSONArray {
        val arr = JSONArray()
        for (r in rules) {
            val obj = JSONObject()
            obj.put("id", r.id)
            obj.put("name", r.name)
            obj.put("enabled", r.enabled)
            if (r.sourceFilter.isNotEmpty()) obj.put("sourceFilter", r.sourceFilter)
            obj.put("pattern", r.pattern)
            obj.put("fixedRecordType", r.fixedRecordType)
            obj.put("defaultCurrency", r.defaultCurrency)
            r.amountGroup?.let { obj.put("amountGroup", it) }
            r.discountGroup?.let { obj.put("discountGroup", it) }
            r.merchantGroup?.let { obj.put("merchantGroup", it) }
            r.accountGroup?.let { obj.put("accountGroup", it) }
            r.toAccountGroup?.let { obj.put("toAccountGroup", it) }
            r.timeGroup?.let { obj.put("timeGroup", it) }
            r.currencyGroup?.let { obj.put("currencyGroup", it) }
            arr.put(obj)
        }
        return arr
    }

    private fun customRegexRulesFromJson(raw: String?): List<NativeCustomRegexRule> {
        if (raw.isNullOrBlank()) return emptyList()
        return try {
            val arr = JSONArray(raw)
            val maps = ArrayList<Map<*, *>>(arr.length())
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                maps.add(jsonToMap(obj))
            }
            normalizeCustomRegexRules(maps)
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
        monitoredPackages: Set<String>? = null,
        customRegexRules: List<Map<*, *>> = emptyList(),
    ) {
        val mode = when (promptMode) {
            PROMPT_MODE_OVERLAY, PROMPT_MODE_SILENT -> promptMode
            else -> PROMPT_MODE_NOTIFICATION
        }
        val normalizedStrictness = normalizeStrictness(captureStrictness)
        val normalizedExcluded = normalizeExcludedKeywords(excludedKeywords)
        val normalizedMonitored = monitoredPackages?.let { normalizeMonitoredPackages(it) }
        val normalizedCustomRegex = normalizeCustomRegexRules(customRegexRules)
        lastKnownStrictness = normalizedStrictness
        lastKnownExcludedKeywords = normalizedExcluded
        lastKnownCustomRegexRules = normalizedCustomRegex
        val excludedJsonStr = stringsToJson(normalizedExcluded).toString()
        val customRegexJsonStr = customRegexRulesToJson(normalizedCustomRegex).toString()
        val categoriesJsonStr = optionsToJson(categories).toString()
        val assetsJsonStr = optionsToJson(assets).toString()
        val monitoredJsonStr = normalizedMonitored?.let { stringsToJson(it).toString() }
        synchronized(lock) {
            val editor = prefs(context).edit()
                .putBoolean(KEY_ENABLE_NOTIFICATION, enableNotificationCapture)
                .putBoolean(KEY_ENABLE_ACCESSIBILITY, enableAccessibilityCapture)
                .putString(KEY_PROMPT_MODE, mode)
                .putString(KEY_CAPTURE_STRICTNESS, normalizedStrictness)
                .putString(KEY_EXCLUDED_KEYWORDS, excludedJsonStr)
                .putString(KEY_CUSTOM_REGEX_RULES, customRegexJsonStr)
                .putString(KEY_CATEGORIES, categoriesJsonStr)
                .putString(KEY_ASSETS, assetsJsonStr)
            if (monitoredJsonStr != null) {
                editor.putString(KEY_MONITORED_PACKAGES, monitoredJsonStr)
            } else {
                editor.remove(KEY_MONITORED_PACKAGES)
            }
            editor.commit()
            val builtConfig = AutoBillNativeConfig(
                enableNotificationCapture = enableNotificationCapture,
                enableAccessibilityCapture = enableAccessibilityCapture,
                promptMode = mode,
                categories = optionsFromJson(categoriesJsonStr),
                assets = optionsFromJson(assetsJsonStr),
                captureStrictness = normalizedStrictness,
                excludedKeywords = normalizedExcluded,
                monitoredPackages = normalizedMonitored ?: DEFAULT_MONITORED_PACKAGES,
                customRegexRules = normalizedCustomRegex,
            )
            cachedConfigSnapshot = CachedConfigSnapshot(
                enableNotification = enableNotificationCapture,
                enableAccessibility = enableAccessibilityCapture,
                promptMode = mode,
                strictnessRaw = normalizedStrictness,
                excludedRaw = excludedJsonStr,
                monitoredRaw = monitoredJsonStr,
                customRegexRaw = customRegexJsonStr,
                categoriesRaw = categoriesJsonStr,
                assetsRaw = assetsJsonStr,
                config = builtConfig,
            )
        }
    }

    fun loadConfig(context: Context): AutoBillNativeConfig {
        synchronized(lock) {
            val p = prefs(context)
            val enableNotif = p.getBoolean(KEY_ENABLE_NOTIFICATION, true)
            val enableA11y = p.getBoolean(KEY_ENABLE_ACCESSIBILITY, true)
            val promptMode = p.getString(KEY_PROMPT_MODE, PROMPT_MODE_NOTIFICATION)
                ?: PROMPT_MODE_NOTIFICATION
            val strictnessRaw = p.getString(KEY_CAPTURE_STRICTNESS, STRICTNESS_STRICT)
            val excludedRaw = p.getString(KEY_EXCLUDED_KEYWORDS, null)
            val monitoredRaw = p.getString(KEY_MONITORED_PACKAGES, null)
            val customRegexRaw = p.getString(KEY_CUSTOM_REGEX_RULES, null)
            val categoriesRaw = p.getString(KEY_CATEGORIES, null)
            val assetsRaw = p.getString(KEY_ASSETS, null)

            val prev = cachedConfigSnapshot
            if (prev != null &&
                prev.enableNotification == enableNotif &&
                prev.enableAccessibility == enableA11y &&
                prev.promptMode == promptMode &&
                prev.strictnessRaw == strictnessRaw &&
                prev.excludedRaw == excludedRaw &&
                prev.monitoredRaw == monitoredRaw &&
                prev.customRegexRaw == customRegexRaw &&
                prev.categoriesRaw == categoriesRaw &&
                prev.assetsRaw == assetsRaw
            ) {
                lastKnownStrictness = prev.config.captureStrictness
                lastKnownExcludedKeywords = prev.config.excludedKeywords
                lastKnownCustomRegexRules = prev.config.customRegexRules
                return prev.config
            }

            val strictness = normalizeStrictness(strictnessRaw)
            val excluded = if (prev != null && prev.excludedRaw == excludedRaw) {
                prev.config.excludedKeywords
            } else {
                keywordsFromJson(excludedRaw)
            }
            val monitored = if (prev != null && prev.monitoredRaw == monitoredRaw) {
                prev.config.monitoredPackages
            } else {
                monitoredPackagesFromJson(monitoredRaw)
            }
            val customRegex = if (prev != null && prev.customRegexRaw == customRegexRaw) {
                prev.config.customRegexRules
            } else {
                customRegexRulesFromJson(customRegexRaw)
            }
            val categories = if (prev != null && prev.categoriesRaw == categoriesRaw) {
                prev.config.categories
            } else {
                optionsFromJson(categoriesRaw)
            }
            val assets = if (prev != null && prev.assetsRaw == assetsRaw) {
                prev.config.assets
            } else {
                optionsFromJson(assetsRaw)
            }
            lastKnownStrictness = strictness
            lastKnownExcludedKeywords = excluded
            lastKnownCustomRegexRules = customRegex
            val built = AutoBillNativeConfig(
                enableNotificationCapture = enableNotif,
                enableAccessibilityCapture = enableA11y,
                promptMode = promptMode,
                categories = categories,
                assets = assets,
                captureStrictness = strictness,
                excludedKeywords = excluded,
                monitoredPackages = monitored,
                customRegexRules = customRegex,
            )
            cachedConfigSnapshot = CachedConfigSnapshot(
                enableNotification = enableNotif,
                enableAccessibility = enableA11y,
                promptMode = promptMode,
                strictnessRaw = strictnessRaw,
                excludedRaw = excludedRaw,
                monitoredRaw = monitoredRaw,
                customRegexRaw = customRegexRaw,
                categoriesRaw = categoriesRaw,
                assetsRaw = assetsRaw,
                config = built,
            )
            return built
        }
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

    private data class ExtractedAmount(
        val formatted: String,
        val hasNegativeSign: Boolean,
        val hasPositiveSign: Boolean,
    )

    private val MAX_AMOUNT_DECIMAL = BigDecimal("88888888888.00")

    private fun parsePositiveDecimalFormatted(rawDigits: String?): String? {
        val cleaned = rawDigits?.replace(",", "")?.trim().orEmpty()
        if (cleaned.isEmpty()) return null
        return try {
            val dec = BigDecimal(cleaned).setScale(2, RoundingMode.HALF_UP)
            if (dec > BigDecimal.ZERO && dec <= MAX_AMOUNT_DECIMAL) dec.toPlainString() else null
        } catch (_: NumberFormatException) {
            null
        }
    }

    private fun stripTrailingLoyaltyTail(text: String): String {
        return stripPostCheckoutPromoLines(text)
    }

    private fun stripPostCheckoutPromoLines(text: String): String {
        val hasCompletedCheckout = CHECKOUT_COMPLETION_ANCHOR_REGEX.containsMatchIn(text)
        val rawLines = text.split('\n')
        val cleanedLines = ArrayList<String>(rawLines.size)
        for (i in rawLines.indices) {
            val trimmed = rawLines[i].replace(TRAILING_LOYALTY_TAIL_REGEX, "").trimEnd()
            if (trimmed.isBlank()) continue
            if (hasCompletedCheckout &&
                i > 0 &&
                POST_CHECKOUT_PROMO_LINE_REGEX.containsMatchIn(trimmed.trim())
            ) {
                continue
            }
            cleanedLines.add(trimmed)
        }
        return cleanedLines.joinToString("\n").trim()
    }

    private fun isWeChatConciseVoucher(lines: List<String>, sanitized: String): Boolean {
        if (WECHAT_CONCISE_ACTION_REGEX.containsMatchIn(sanitized)) return true
        if (lines.isNotEmpty() && lines.first() == "微信支付") {
            return lines.any { STRICT_STANDALONE_LINE_REGEX.containsMatchIn(it) }
        }
        return false
    }

    private fun extractPrimaryAmount(
        sanitized: String,
        lines: List<String>,
        mode: String,
    ): ExtractedAmount? {
        val scrubbed = sanitized
            .replace(SCRUB_INTERFERENCE_REGEX, " ")
            .replace(SCRUB_SUFFIX_COUPON_REGEX, " ")

        for (regex in listOf(EXPLICIT_ACTION_AMOUNT_REGEX, AMOUNT_BEFORE_ACTION_REGEX)) {
            val match = regex.find(scrubbed)
            if (match != null) {
                val sign = match.groupValues.getOrNull(1).orEmpty()
                val formatted = parsePositiveDecimalFormatted(match.groupValues.getOrNull(2))
                if (formatted != null) {
                    return ExtractedAmount(formatted, sign == "-", sign == "+")
                }
            }
        }

        val hasStrictContext =
            STRICT_VOUCHER_CONTEXT_REGEX.containsMatchIn(sanitized) ||
                isWeChatConciseVoucher(lines, sanitized)
        val hasContext = when (mode) {
            STRICTNESS_STRICT -> hasStrictContext
            STRICTNESS_BALANCED ->
                hasStrictContext || BALANCED_PAYMENT_CONTEXT_REGEX.containsMatchIn(sanitized)
            else -> true
        }

        if (hasContext) {
            val symMatch = AMOUNT_AFTER_SYMBOL.find(scrubbed)
            if (symMatch != null) {
                val sign = symMatch.groupValues.getOrNull(1).orEmpty().ifEmpty {
                    symMatch.groupValues.getOrNull(2).orEmpty()
                }
                val formatted = parsePositiveDecimalFormatted(symMatch.groupValues.getOrNull(3))
                if (formatted != null) {
                    return ExtractedAmount(formatted, sign == "-", sign == "+")
                }
            }
            val fxMatch = FOREIGN_CURRENCY_AMOUNT_REGEX.find(scrubbed)
            if (fxMatch != null) {
                val sign = fxMatch.groupValues.getOrNull(1).orEmpty().ifEmpty {
                    fxMatch.groupValues.getOrNull(2).orEmpty()
                }
                val digits = fxMatch.groupValues.getOrNull(3).orEmpty()
                val formatted = parsePositiveDecimalFormatted(digits)
                if (formatted != null) {
                    return ExtractedAmount(formatted, sign == "-", sign == "+")
                }
            }
            val signedDec = SIGNED_DECIMAL_AMOUNT_REGEX.find(scrubbed)
            if (signedDec != null) {
                val sign = signedDec.groupValues.getOrNull(1).orEmpty()
                val formatted = parsePositiveDecimalFormatted(signedDec.groupValues.getOrNull(2))
                if (formatted != null) {
                    return ExtractedAmount(formatted, sign == "-", sign == "+")
                }
            }
            if (mode != STRICTNESS_STRICT) {
                val broad = AMOUNT_BEFORE_YUAN.find(scrubbed)
                if (broad != null) {
                    val formatted = parsePositiveDecimalFormatted(broad.groupValues.getOrNull(1))
                    if (formatted != null) {
                        return ExtractedAmount(formatted, hasNegativeSign = false, hasPositiveSign = false)
                    }
                }
            }
            val useStrictLine = mode != STRICTNESS_RELAXED
            val lineRegex = if (useStrictLine) {
                STRICT_STANDALONE_LINE_REGEX
            } else {
                RELAXED_STANDALONE_LINE_REGEX
            }
            for (rawLine in scrubbed.split('\n')) {
                val line = rawLine.trim()
                if (line.isEmpty()) continue
                val match = lineRegex.find(line)
                if (match != null) {
                    val sign: String
                    val digits: String?
                    if (useStrictLine) {
                        val g3 = match.groupValues.getOrNull(3).orEmpty()
                        if (g3.isNotEmpty()) {
                            sign = match.groupValues.getOrNull(1).orEmpty().ifEmpty {
                                match.groupValues.getOrNull(2).orEmpty()
                            }
                            digits = g3
                        } else {
                            sign = match.groupValues.getOrNull(4).orEmpty()
                            digits = match.groupValues.getOrNull(5)
                        }
                    } else {
                        sign = match.groupValues.getOrNull(1).orEmpty().ifEmpty {
                            match.groupValues.getOrNull(2).orEmpty()
                        }
                        digits = match.groupValues.getOrNull(3)
                    }
                    val formatted = parsePositiveDecimalFormatted(digits)
                    if (formatted != null) {
                        return ExtractedAmount(formatted, sign == "-", sign == "+")
                    }
                }
            }
        }

        if (mode == STRICTNESS_RELAXED) {
            val balanceScrubbed = sanitized.replace(SCRUB_BALANCE_ONLY_REGEX, " ")
            val sym = AMOUNT_AFTER_SYMBOL.find(balanceScrubbed)
            if (sym != null) {
                val sign = sym.groupValues.getOrNull(1).orEmpty().ifEmpty {
                    sym.groupValues.getOrNull(2).orEmpty()
                }
                val formatted = parsePositiveDecimalFormatted(sym.groupValues.getOrNull(3))
                if (formatted != null) {
                    return ExtractedAmount(formatted, sign == "-", sign == "+")
                }
            }
            val fx = FOREIGN_CURRENCY_AMOUNT_REGEX.find(balanceScrubbed)
            if (fx != null) {
                val sign = fx.groupValues.getOrNull(1).orEmpty().ifEmpty {
                    fx.groupValues.getOrNull(2).orEmpty()
                }
                val digits = fx.groupValues.getOrNull(3).orEmpty()
                val formatted = parsePositiveDecimalFormatted(digits)
                if (formatted != null) {
                    return ExtractedAmount(formatted, sign == "-", sign == "+")
                }
            }
            val yuan = AMOUNT_BEFORE_YUAN.find(balanceScrubbed)
            if (yuan != null) {
                val formatted = parsePositiveDecimalFormatted(yuan.groupValues.getOrNull(1))
                if (formatted != null) {
                    return ExtractedAmount(formatted, hasNegativeSign = false, hasPositiveSign = false)
                }
            }
        }
        return null
    }

    internal data class CustomRegexNativeHit(
        val amountFormatted: String,
        val grossFormatted: String,
        val discountFormatted: String?,
        val candidateAmounts: Set<String>,
        val isIncome: Boolean,
        val merchant: String,
        val accountHint: String?,
        val currencySymbol: String,
    )

    internal fun hasWildcardOrNonPackageCustomRegex(config: AutoBillNativeConfig): Boolean {
        for (rule in config.customRegexRules) {
            if (!rule.enabled) continue
            val filter = rule.sourceFilter.trim()
            if (filter.isEmpty()) return true
            val tokens = filter.split(Regex("""[,，|；;\s]+"""))
                .map { it.trim().lowercase(Locale.ROOT) }
                .filter { it.isNotEmpty() }
            for (token in tokens) {
                if (!token.contains('.') && token != "微信" && token != "支付宝") {
                    return true
                }
            }
        }
        return false
    }

    internal fun explicitCustomPackageFilters(config: AutoBillNativeConfig): Set<String> {
        val out = LinkedHashSet<String>()
        for (rule in config.customRegexRules) {
            if (!rule.enabled) continue
            val filter = rule.sourceFilter.trim()
            if (filter.isEmpty()) continue
            val tokens = filter.split(Regex("""[,，|；;\s]+"""))
                .map { it.trim() }
                .filter { it.isNotEmpty() && it.contains('.') }
            for (token in tokens) {
                if (token !in ALL_SUPPORTED_PACKAGES) {
                    out.add(token)
                }
            }
        }
        return out
    }

    internal fun canInspectUnlistedPackage(pkg: String, config: AutoBillNativeConfig): Boolean {
        val trimmed = pkg.trim()
        if (trimmed.isEmpty()) return false
        val lower = trimmed.lowercase(Locale.ROOT)
        if (lower == "com.tallyisle.app" ||
            lower == "android" ||
            lower == "com.android.systemui" ||
            lower == "com.android.settings" ||
            lower.contains("inputmethod") ||
            lower.contains(".launcher")
        ) {
            return false
        }
        if (trimmed in ALL_SUPPORTED_PACKAGES) return false
        for (rule in config.customRegexRules) {
            if (!rule.enabled) continue
            val filter = rule.sourceFilter.trim()
            if (filter.isEmpty()) return true
            val tokens = filter.split(Regex("""[,，|；;\s]+"""))
                .map { it.trim().lowercase(Locale.ROOT) }
                .filter { it.isNotEmpty() }
            for (token in tokens) {
                if (token.contains('.')) {
                    if (lower == token || lower.contains(token)) return true
                } else if (token != "微信" && token != "支付宝") {
                    return true
                }
            }
        }
        return false
    }

    private fun truncateForCustomRegex(text: String): String {
        val sliced = if (text.length <= MAX_CUSTOM_REGEX_INPUT_LEN) {
            text
        } else {
            val cpCount = text.codePointCount(0, text.length)
            if (cpCount <= MAX_CUSTOM_REGEX_INPUT_LEN) {
                text
            } else {
                val endOffset = text.offsetByCodePoints(0, MAX_CUSTOM_REGEX_INPUT_LEN)
                text.substring(0, endOffset)
            }
        }
        var hasFullwidthDigit = false
        for (i in sliced.indices) {
            val cu = sliced[i].code
            if (cu in 0xFF10..0xFF19) {
                hasFullwidthDigit = true
                break
            }
        }
        if (!hasFullwidthDigit) return sliced
        val sb = StringBuilder(sliced.length)
        for (i in sliced.indices) {
            val ch = sliced[i]
            val cu = ch.code
            if (cu in 0xFF10..0xFF19) {
                sb.append((cu - 0xFF10 + 0x30).toChar())
            } else {
                sb.append(ch)
            }
        }
        return sb.toString()
    }

    private fun matchesCustomSourceFilter(
        sourceFilter: String,
        packageName: String?,
        appName: String,
        headerLine: String? = null,
    ): Boolean {
        val trimmed = sourceFilter.trim()
        if (trimmed.isEmpty()) return true
        val rawPkg = packageName?.trim().orEmpty()
        val pkg = rawPkg.lowercase(Locale.ROOT)
        val friendly = appName.trim().lowercase(Locale.ROOT)
        val allowHeaderMatch = rawPkg.isEmpty() || rawPkg !in ALL_SUPPORTED_PACKAGES
        val cleanHeader = if (allowHeaderMatch && !headerLine.isNullOrBlank()) {
            headerLine.trim().take(40).lowercase(Locale.ROOT)
        } else {
            ""
        }
        val tokens = trimmed.split(Regex("""[,，|；;\s]+"""))
            .map { it.trim().lowercase(Locale.ROOT) }
            .filter { it.isNotEmpty() }
        for (token in tokens) {
            if (pkg.isNotEmpty() && (pkg == token || pkg.contains(token))) return true
            if (friendly.isNotEmpty() && friendly != "自动识别" &&
                (friendly == token || friendly.contains(token))
            ) {
                return true
            }
            if (cleanHeader.isNotEmpty() &&
                token != "短信" &&
                token != "微信" &&
                token != "支付宝" &&
                cleanHeader.contains(token)
            ) {
                return true
            }
        }
        return false
    }

    private fun readMatcherGroup(
        matcher: Matcher,
        groupName: String,
        fallbackIndex: Int?,
        defaultFirstGroup: Boolean = false,
    ): String? {
        var hadNamedGroup = false
        try {
            val named = matcher.group(groupName)?.trim()
            hadNamedGroup = true
            if (!named.isNullOrEmpty()) return named
        } catch (_: IllegalArgumentException) {
            // Group name not declared in pattern; try numeric fallback.
        }
        if (fallbackIndex != null && fallbackIndex >= 1 && fallbackIndex <= matcher.groupCount()) {
            val indexed = matcher.group(fallbackIndex)?.trim()
            if (!indexed.isNullOrEmpty()) return indexed
        }
        if (defaultFirstGroup && !hadNamedGroup && fallbackIndex == null && matcher.groupCount() >= 1) {
            val g1 = matcher.group(1)?.trim()
            if (!g1.isNullOrEmpty()) return g1
        }
        return null
    }

    private fun currencySymbolForCodeOrText(rawCodeOrText: String?, defaultCode: String): String {
        if (!rawCodeOrText.isNullOrBlank()) {
            val sym = detectCurrencySymbol("$rawCodeOrText 1")
            if (sym != "¥" || Regex("""(?:人民币|CNY|RMB|[¥￥])""", RegexOption.IGNORE_CASE).containsMatchIn(rawCodeOrText)) {
                return sym
            }
        }
        return when (defaultCode.uppercase(Locale.ROOT)) {
            "USD" -> "$"
            "HKD" -> "HK$"
            "EUR" -> "€"
            "GBP" -> "£"
            "JPY" -> "JP¥"
            else -> "¥"
        }
    }

    private val CUSTOM_DIGIT_EXTRACTOR_REGEX = Regex(
        """(?<![\d.,])((?:\d{1,3}(?:,\d{3})+|\d{1,4}(?:,\d{4})+|\d+)(?:\.\d{1,4})?)(?![\d.,])""",
    )
    private val CUSTOM_NEG_SIGN_REGEX = Regex("""(?:^|[¥￥$€£\s])-(?=\s*[¥￥$€£\d])""")
    private val CUSTOM_POS_SIGN_REGEX = Regex("""(?:^|[¥￥$€£\s])\+(?=\s*[¥￥$€£\d])""")
    private val CUSTOM_ORDER_GROSS_LABEL_REGEX = Regex(
        """(?:订单金额|商品金额|商品总价|应付金额|原价|消费金额)[：:\s]*[+-]?[¥￥$€£]?\s*((?:\d{1,3}(?:,\d{3})+|\d{1,4}(?:,\d{4})+|\d+)(?:\.\d{1,4})?)(?![\d.,])""",
        RegexOption.IGNORE_CASE,
    )
    private val CUSTOM_NET_PAID_LABEL_REGEX = Regex(
        """(?:实付|实际支付|实扣|实际扣款|支付金额|付款金额|扣款金额|折后(?:实付|金额|价)?|补贴后(?:实付|金额)?|券后(?:实付|金额|价)?|优惠后(?:实付|金额)?)(?:金额)?[：:\s]*[+-]?[¥￥$€£]?\s*((?:\d{1,3}(?:,\d{3})+|\d{1,4}(?:,\d{4})+|\d+)(?:\.\d{1,4})?)(?![\d.,])""",
        RegexOption.IGNORE_CASE,
    )

    private fun passesPreCustomAntiNoiseGates(
        sanitized: String,
        lines: List<String>,
        strictness: String,
    ): Boolean {
        val mode = normalizeStrictness(strictness)
        if (mode == STRICTNESS_RELAXED) return true
        if (lines.isEmpty()) return false
        if (NON_LEDGER_TITLE_REGEX.containsMatchIn(lines.first())) return false
        if (UNPAID_OR_FAILED_REGEX.containsMatchIn(sanitized) ||
            INVENTORY_REMINDER_REGEX.containsMatchIn(sanitized) ||
            MARKETING_PROMO_REGEX.containsMatchIn(sanitized)
        ) {
            return false
        }
        val scrubbedForCouponGate = sanitized
            .replace(SCRUB_INTERFERENCE_REGEX, " ")
            .replace(SCRUB_SUFFIX_COUPON_REGEX, " ")
        if (GENERALIZED_COUPON_FUND_REGEX.containsMatchIn(scrubbedForCouponGate)) {
            return false
        }
        if (!REPAYMENT_COMPLETED_REGEX.containsMatchIn(sanitized) &&
            (PERIODIC_SUMMARY_DIGEST_REGEX.containsMatchIn(sanitized) ||
                CREDIT_BILL_REMINDER_REGEX.containsMatchIn(sanitized))
        ) {
            return false
        }
        return true
    }

    internal fun matchCustomRegexRules(
        normalizedText: String,
        packageName: String?,
        rules: List<NativeCustomRegexRule>,
        strictness: String = lastKnownStrictness,
        sanitizedForWechatCheck: String? = null,
    ): CustomRegexNativeHit? {
        if (rules.isEmpty()) return null
        val truncated = truncateForCustomRegex(normalizedText)
        val pkg = packageName?.trim().orEmpty()
        val appName = friendlyAppName(pkg, truncated)
        val lines = truncated.split('\n').map { it.trim() }.filter { it.isNotEmpty() }
        if (lines.isEmpty()) return null
        val headerLine = lines.firstOrNull()
        val mode = normalizeStrictness(strictness)
        val sanitized = sanitizedForWechatCheck ?: stripTrailingLoyaltyTail(normalizedText)
        val isWechatUnofficial = mode != STRICTNESS_RELAXED &&
            (pkg == "com.tencent.mm" || pkg == "微信") &&
            !WECHAT_OFFICIAL_CHANNEL_REGEX.containsMatchIn(sanitized)

        for (rule in rules) {
            if (!rule.enabled) continue
            if (isWechatUnofficial && rule.sourceFilter.trim().isEmpty()) continue
            if (!matchesCustomSourceFilter(rule.sourceFilter, packageName, appName, headerLine)) continue
            val compiled = rule.compiledPattern ?: try {
                if (!isSafeCustomRegexPattern(rule.pattern)) null else Pattern.compile(rule.pattern, Pattern.MULTILINE)
            } catch (_: Throwable) {
                null
            } ?: continue

            try {
                val matcher = compiled.matcher(truncated)
                var attempts = 0
                var matchedNonEmpty = false
                while (attempts < 8 && matcher.find()) {
                    attempts++
                    if (matcher.end() > matcher.start()) {
                        matchedNonEmpty = true
                        break
                    }
                }
                if (!matchedNonEmpty) continue

                val rawAmount = readMatcherGroup(
                    matcher,
                    "amount",
                    rule.amountGroup,
                    defaultFirstGroup = true,
                ) ?: continue
                val numMatch = CUSTOM_DIGIT_EXTRACTOR_REGEX.find(rawAmount) ?: continue
                val primaryFormatted = parsePositiveDecimalFormatted(numMatch.groupValues.getOrNull(1)) ?: continue
                val primaryDec = BigDecimal(primaryFormatted)

                val candidateAmounts = LinkedHashSet<String>()
                candidateAmounts.add(primaryFormatted)
                var displayFormatted = primaryFormatted
                var grossFormatted = primaryFormatted
                var effectiveDiscountFormatted: String? = null

                val rawDiscount = readMatcherGroup(matcher, "discount", rule.discountGroup)
                val discMatch = rawDiscount?.let { CUSTOM_DIGIT_EXTRACTOR_REGEX.find(it) }
                val discFormatted = discMatch?.let { parsePositiveDecimalFormatted(it.groupValues.getOrNull(1)) }
                    ?: extractDiscountFormatted(truncated)
                if (discFormatted != null) {
                    val discDec = BigDecimal(discFormatted)
                    val netPaidMatch = CUSTOM_NET_PAID_LABEL_REGEX.find(truncated)
                    val netPaidDec = netPaidMatch
                        ?.let { parsePositiveDecimalFormatted(it.groupValues.getOrNull(1)) }
                        ?.let { BigDecimal(it) }
                    val orderGrossMatch = CUSTOM_ORDER_GROSS_LABEL_REGEX.find(truncated)
                    val orderGrossDec = orderGrossMatch
                        ?.let { parsePositiveDecimalFormatted(it.groupValues.getOrNull(1)) }
                        ?.let { BigDecimal(it) }
                    if (orderGrossDec != null &&
                        netPaidDec != null &&
                        orderGrossDec > netPaidDec &&
                        (primaryDec.compareTo(netPaidDec) == 0 || primaryDec.compareTo(orderGrossDec) == 0) &&
                        discDec <= orderGrossDec.subtract(netPaidDec)
                    ) {
                        val grossStr = orderGrossDec.setScale(2, RoundingMode.HALF_UP).toPlainString()
                        val netStr = netPaidDec.setScale(2, RoundingMode.HALF_UP).toPlainString()
                        val totalDiffStr = orderGrossDec.subtract(netPaidDec)
                            .setScale(2, RoundingMode.HALF_UP)
                            .toPlainString()
                        candidateAmounts.add(grossStr)
                        candidateAmounts.add(netStr)
                        grossFormatted = grossStr
                        displayFormatted = netStr
                        effectiveDiscountFormatted = totalDiffStr
                    } else if (netPaidDec != null && netPaidDec.compareTo(primaryDec) == 0) {
                        val upgradedGross = primaryDec.add(discDec).setScale(2, RoundingMode.HALF_UP)
                        if (upgradedGross <= MAX_AMOUNT_DECIMAL) {
                            val grossStr = upgradedGross.toPlainString()
                            candidateAmounts.add(grossStr)
                            grossFormatted = grossStr
                            effectiveDiscountFormatted = discFormatted
                        }
                        displayFormatted = primaryFormatted
                    } else if (orderGrossDec != null &&
                        orderGrossDec.compareTo(primaryDec.add(discDec)) == 0
                    ) {
                        val grossStr = orderGrossDec.toPlainString()
                        candidateAmounts.add(grossStr)
                        grossFormatted = grossStr
                        effectiveDiscountFormatted = discFormatted
                        displayFormatted = primaryFormatted
                    } else if (discDec < primaryDec) {
                        val netAfterDisc = primaryDec.subtract(discDec).setScale(2, RoundingMode.HALF_UP)
                        if (netAfterDisc > BigDecimal.ZERO) {
                            val netStr = netAfterDisc.toPlainString()
                            candidateAmounts.add(netStr)
                            displayFormatted = netStr
                            grossFormatted = primaryFormatted
                            effectiveDiscountFormatted = discFormatted
                        }
                    } else if (discDec.compareTo(primaryDec) == 0) {
                        displayFormatted = "0.00"
                        grossFormatted = primaryFormatted
                        effectiveDiscountFormatted = discFormatted
                    }
                }

                val hasNeg = CUSTOM_NEG_SIGN_REGEX.containsMatchIn(rawAmount)
                val hasPos = CUSTOM_POS_SIGN_REGEX.containsMatchIn(rawAmount)
                val rawAccount = readMatcherGroup(matcher, "account", rule.accountGroup)
                val rawToAccount = readMatcherGroup(matcher, "toAccount", rule.toAccountGroup)
                val isIncome = when (rule.fixedRecordType) {
                    "income" -> true
                    "expense", "transfer" -> false
                    else -> if (!rawToAccount.isNullOrEmpty()) {
                        false
                    } else {
                        detectIsIncome(truncated, hasNeg, hasPos)
                    }
                }
                val rawMerchant = readMatcherGroup(matcher, "merchant", rule.merchantGroup).orEmpty()
                val merchant = if (rawMerchant.isNotEmpty()) {
                    rawMerchant.take(40)
                } else {
                    extractMerchantPreview(truncated, lines)
                }
                val accountHint = rawAccount?.takeIf { it.isNotEmpty() } ?: extractAccount1Preview(truncated)
                val rawCurrency = readMatcherGroup(matcher, "currency", rule.currencyGroup)
                val symbol = currencySymbolForCodeOrText(
                    rawCurrency ?: rawAmount.takeIf { detectCurrencySymbol(it) != "¥" } ?: truncated,
                    rule.defaultCurrency,
                )
                return CustomRegexNativeHit(
                    amountFormatted = displayFormatted,
                    grossFormatted = grossFormatted,
                    discountFormatted = effectiveDiscountFormatted,
                    candidateAmounts = candidateAmounts,
                    isIncome = isIncome,
                    merchant = merchant,
                    accountHint = accountHint,
                    currencySymbol = symbol,
                )
            } catch (_: Throwable) {
                continue
            }
        }
        return null
    }

    internal fun matchesCustomRegexOnly(
        text: String,
        excludedKeywords: List<String> = lastKnownExcludedKeywords,
        packageName: String? = null,
        customRegexRules: List<NativeCustomRegexRule> = lastKnownCustomRegexRules,
        strictness: String = lastKnownStrictness,
    ): Boolean {
        if (customRegexRules.isEmpty()) return false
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
        val lines = sanitized.split('\n').map { it.trim() }.filter { it.isNotEmpty() }
        if (!passesPreCustomAntiNoiseGates(sanitized, lines, strictness)) {
            return false
        }
        return matchCustomRegexRules(
            normalized,
            packageName,
            customRegexRules,
            strictness,
            sanitized,
        ) != null
    }

    internal fun looksLikePaymentText(
        text: String,
        strictness: String = lastKnownStrictness,
        excludedKeywords: List<String> = lastKnownExcludedKeywords,
        packageName: String? = null,
        customRegexRules: List<NativeCustomRegexRule> = lastKnownCustomRegexRules,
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
        val prelimLines = sanitized.split('\n').map { it.trim() }.filter { it.isNotEmpty() }
        if (prelimLines.isNotEmpty() &&
            passesPreCustomAntiNoiseGates(sanitized, prelimLines, strictness) &&
            matchCustomRegexRules(
                normalized,
                packageName,
                customRegexRules,
                strictness,
                sanitized,
            ) != null
        ) {
            return true
        }

        if (sanitized.isEmpty() || sanitized.none { it in '0'..'9' }) return false

        val lines = prelimLines
        if (lines.isEmpty()) return false

        val mode = normalizeStrictness(strictness)
        if (mode != STRICTNESS_RELAXED) {
            if (NON_LEDGER_TITLE_REGEX.containsMatchIn(lines.first())) return false
            if (UNPAID_OR_FAILED_REGEX.containsMatchIn(sanitized) ||
                INVENTORY_REMINDER_REGEX.containsMatchIn(sanitized) ||
                MARKETING_PROMO_REGEX.containsMatchIn(sanitized)
            ) {
                return false
            }
            val scrubbedForCouponGate = sanitized
                .replace(SCRUB_INTERFERENCE_REGEX, " ")
                .replace(SCRUB_SUFFIX_COUPON_REGEX, " ")
            if (GENERALIZED_COUPON_FUND_REGEX.containsMatchIn(scrubbedForCouponGate)) {
                return false
            }
            if (!REPAYMENT_COMPLETED_REGEX.containsMatchIn(sanitized) &&
                (PERIODIC_SUMMARY_DIGEST_REGEX.containsMatchIn(sanitized) ||
                    CREDIT_BILL_REMINDER_REGEX.containsMatchIn(sanitized))
            ) {
                return false
            }

            val pkg = packageName?.trim().orEmpty()
            if (pkg == "com.tencent.mm") {
                if (!WECHAT_OFFICIAL_CHANNEL_REGEX.containsMatchIn(sanitized)) return false
            } else if (pkg in BANK_APP_PACKAGES) {
                if (!BANK_CHANNEL_HEADER_OR_ACCOUNT_REGEX.containsMatchIn(sanitized)) return false
            } else if (pkg in ECOMMERCE_APP_PACKAGES) {
                if (!ECOMMERCE_COMPLETION_REGEX.containsMatchIn(sanitized)) return false
            }
        }

        return extractPrimaryAmount(sanitized, lines, mode) != null
    }

    /** Extracts exact `BigDecimal` preview fields (zero `Double`) for cold-background notification. */
    fun extractNativePreview(event: CapturedPaymentEvent): NativeCapturePreview {
        val pkg = event.packageName.trim()
        val raw = event.rawText.replace("\r\n", "\n").trim()
        val appName = friendlyAppName(pkg, raw)
        if (raw.isNotEmpty() && !OTP_NOISE_REGEX.containsMatchIn(raw)) {
            val customHit = matchCustomRegexRules(raw, pkg, lastKnownCustomRegexRules)
            if (customHit != null) {
                return NativeCapturePreview(
                    appName = appName,
                    amountFormatted = customHit.amountFormatted,
                    currencySymbol = customHit.currencySymbol,
                    isIncome = customHit.isIncome,
                    merchant = customHit.merchant,
                )
            }
        }
        val currencySymbol = detectCurrencySymbol(raw)
        val sanitized = stripTrailingLoyaltyTail(raw)
        val lines = sanitized.split('\n').map { it.trim() }.filter { it.isNotEmpty() }
        if (lines.isEmpty()) {
            return NativeCapturePreview(
                appName = appName,
                amountFormatted = null,
                currencySymbol = currencySymbol,
                isIncome = false,
                merchant = "",
            )
        }
        val extracted = extractPrimaryAmount(sanitized, lines, lastKnownStrictness)
            ?: extractPrimaryAmount(sanitized, lines, STRICTNESS_RELAXED)
        val isIncome = if (extracted != null) {
            detectIsIncome(sanitized, extracted.hasNegativeSign, extracted.hasPositiveSign)
        } else {
            false
        }
        val merchant = extractMerchantPreview(sanitized, lines)
        return NativeCapturePreview(
            appName = appName,
            amountFormatted = extracted?.formatted,
            currencySymbol = currencySymbol,
            isIncome = isIncome,
            merchant = merchant,
        )
    }

    private fun friendlyAppName(pkg: String, rawText: String): String {
        PACKAGE_FRIENDLY_NAMES[pkg]?.let { return it }
        if (pkg.isNotEmpty()) return pkg
        if (rawText.contains("微信支付") || rawText.contains("微信红包") || rawText.contains("微信转账")) {
            return "微信"
        }
        if (rawText.contains("支付宝") || rawText.contains("花呗") || rawText.contains("余额宝")) {
            return "支付宝"
        }
        if (rawText.contains("抖音支付") || rawText.contains("抖音月付")) return "抖音"
        if (rawText.contains("云闪付")) return "云闪付"
        if (rawText.contains("数字人民币")) return "数字人民币"
        if (Regex("""尾号\d{4}|【[^】]{0,12}(?:银行|农信|信用社|信用卡|邮储)""").containsMatchIn(rawText)) {
            return "短信"
        }
        return "自动识别"
    }

    private fun detectCurrencySymbol(text: String): String {
        if (Regex("""(?:HK\$|HKD|港币|港元)""", RegexOption.IGNORE_CASE).containsMatchIn(text)) {
            return "HK$"
        }
        if (Regex("""(?:US\$|USD|美元|(?<![A-Za-z])\$\s*\d)""", RegexOption.IGNORE_CASE).containsMatchIn(text)) {
            return "$"
        }
        if (Regex("""(?:EUR|€|欧元)""", RegexOption.IGNORE_CASE).containsMatchIn(text)) {
            return "€"
        }
        if (Regex("""(?:GBP|£|英镑)""", RegexOption.IGNORE_CASE).containsMatchIn(text)) {
            return "£"
        }
        if (Regex("""(?:JPY|JP¥|日元)""", RegexOption.IGNORE_CASE).containsMatchIn(text)) {
            return "JP¥"
        }
        return "¥"
    }

    private fun detectIsIncome(
        text: String,
        hasNegativeSign: Boolean,
        hasPositiveSign: Boolean,
    ): Boolean {
        if (TRANSFER_CUE_REGEX.containsMatchIn(text)) return false
        if (hasNegativeSign && !hasPositiveSign) return false
        if (REFUND_CUE_REGEX.containsMatchIn(text)) return true
        if (INCOME_AMOUNT_BEFORE_CUE_REGEX.containsMatchIn(text)) return true
        if (EXPENSE_AMOUNT_BEFORE_CUE_REGEX.containsMatchIn(text)) return false
        if (EXPLICIT_EXPENSE_COMPLETION_REGEX.containsMatchIn(text)) return false
        if (EXPLICIT_INCOMING_NOTICE_REGEX.containsMatchIn(text)) return true
        if (INCOME_CUE_REGEX.containsMatchIn(text)) {
            if (!PAYEE_FIELD_REGEX.containsMatchIn(text) || hasPositiveSign) return true
        }
        return hasPositiveSign && !hasNegativeSign
    }

    private val BARE_BANK_SENDER_TITLE_REGEX = Regex(
        """^(?:(?:中国)?(?:招商|工商|建设|农业|中国|交通|邮储|邮政储蓄|中信|光大|浦发|民生|兴业|平安|华夏|广发|浙商|渤海|恒丰|北京|上海|江苏|宁波|南京|杭州|徽商|众安|微众|网商)银行(?:信用卡|掌上生活|买单吧|动卡空间|发现精彩|口袋银行|缤纷生活)?|掌上生活|买单吧|动卡空间|发现精彩|平安口袋银行|缤纷生活)$""",
    )

    private fun isGenericTitleOrStatus(value: String): Boolean {
        val trimmed = value.trim()
        if (trimmed.isEmpty()) return true
        if (trimmed in GENERIC_MERCHANT_NOISE_TOKENS) return true
        if (BARE_BANK_SENDER_TITLE_REGEX.matches(trimmed)) return true
        if (NON_LEDGER_TITLE_REGEX.containsMatchIn(trimmed)) return true
        if (COMPOUND_MODULE_STATUS_REGEX.containsMatchIn(trimmed)) return true
        val sep = Regex("""[：:\-—·|]""").find(trimmed)
        if (sep != null) {
            val left = trimmed.substring(0, sep.range.first).trim()
            val right = trimmed.substring(sep.range.last + 1).trim()
            if (left in GENERIC_MERCHANT_NOISE_TOKENS && right in GENERIC_MERCHANT_NOISE_TOKENS) {
                return true
            }
        }
        return false
    }

    private fun isBankCardNarrativeWithoutMerchant(line: String): Boolean {
        if (GENERIC_NARRATIVE_LINE_REGEX.containsMatchIn(line)) return true
        if (CARD_HEADER_LINE_REGEX.containsMatchIn(line)) return true
        if (CARD_ACTION_LINE_REGEX.containsMatchIn(line)) return true
        if (PERIODIC_SUMMARY_DIGEST_REGEX.containsMatchIn(line) ||
            CREDIT_BILL_REMINDER_REGEX.containsMatchIn(line) ||
            INVENTORY_REMINDER_REGEX.containsMatchIn(line) ||
            MARKETING_PROMO_REGEX.containsMatchIn(line)
        ) {
            return true
        }
        val lineScrubbed = line
            .replace(SCRUB_INTERFERENCE_REGEX, " ")
            .replace(SCRUB_SUFFIX_COUPON_REGEX, " ")
        if (GENERALIZED_COUPON_FUND_REGEX.containsMatchIn(lineScrubbed)) {
            return true
        }
        return false
    }

    private fun extractAccount1Preview(text: String): String? {
        val explicit = ACCOUNT_FIELD_REGEX.find(text)
        if (explicit != null) {
            val v = explicit.groupValues[1].trim()
            if (v.isNotEmpty()) return v
        }
        val tail = CARD_TAIL_REGEX.find(text)?.groupValues?.getOrNull(1)?.trim()
        val bank = BANK_NAME_REGEX.find(text)?.groupValues?.getOrNull(1)?.trim()
        if (bank != null && tail != null && !tail.contains(bank)) {
            return "$bank$tail"
        }
        return tail ?: bank
    }

    private fun extractMerchantPreview(text: String, lines: List<String>): String {
        val account1 = extractAccount1Preview(text)
        val explicit = EXPLICIT_MERCHANT_REGEX.find(text)
        if (explicit != null) {
            val candidate = explicit.groupValues[1].trim()
            if (candidate.isNotEmpty() && !isGenericTitleOrStatus(candidate)) {
                return candidate.take(40)
            }
        }
        val smsAt = SMS_AT_MERCHANT_REGEX.find(text)
        if (smsAt != null) {
            val candidate = smsAt.groupValues[1].trim()
            if (candidate.isNotEmpty() && !isGenericTitleOrStatus(candidate)) {
                return candidate.take(40)
            }
        }
        val transferTarget = TRANSFER_TARGET_REGEX.find(text)
        if (transferTarget != null) {
            return "转账给${transferTarget.groupValues[1].trim()}".take(40)
        }
        for (line in lines) {
            var cleaned = line.replace(BRACKET_HEADER_REGEX, "").trim()
            if (cleaned.isEmpty() || isGenericTitleOrStatus(cleaned)) continue
            if (PURE_AMOUNT_LINE_REGEX.containsMatchIn(cleaned)) continue
            if (cleaned.replace(SCRUB_INTERFERENCE_REGEX, "").trim().isEmpty()) continue
            if (METADATA_LINE_PREFIX_REGEX.containsMatchIn(cleaned)) continue
            if (isBankCardNarrativeWithoutMerchant(cleaned)) continue
            if (INLINE_AMOUNT_TOKEN_REGEX.containsMatchIn(cleaned)) {
                cleaned = cleaned
                    .replace(SCRUB_INTERFERENCE_REGEX, " ")
                    .replace(SCRUB_SUFFIX_COUPON_REGEX, " ")
                    .replace(INLINE_AMOUNT_TOKEN_REGEX, " ")
                    .replace(EDGE_GENERIC_PHRASE_REGEX, "")
                    .trim()
                if (cleaned.isEmpty() ||
                    isGenericTitleOrStatus(cleaned) ||
                    isBankCardNarrativeWithoutMerchant(cleaned)
                ) {
                    continue
                }
            }
            if (account1 != null && cleaned == account1) continue
            return cleaned.take(40)
        }
        return ""
    }

    /**
     * Entry point for both capture channels. Applies the business switch of the channel, the
     * per-app monitoring whitelist, the 4-layer payment-text heuristic, and the cross-channel
     * 15 second de-duplication, then delivers the event live or persists it.
     */
    fun ingestCaptured(context: Context, event: CapturedPaymentEvent): Boolean {
        val appContext = context.applicationContext ?: context
        val config = loadConfig(appContext)
        val allowed = when (event.channel) {
            CHANNEL_NOTIFICATION -> config.enableNotificationCapture
            CHANNEL_ACCESSIBILITY -> config.enableAccessibilityCapture
            else -> true
        }
        if (!allowed) return false
        val pkg = event.packageName.trim()
        if (pkg.isEmpty()) return false
        val monitoredBuiltIn = pkg in config.monitoredPackages
        val unlistedCustomAllowed = !monitoredBuiltIn && canInspectUnlistedPackage(pkg, config)
        if (!monitoredBuiltIn && !unlistedCustomAllowed) return false
        val passedTextGate = if (unlistedCustomAllowed) {
            matchesCustomRegexOnly(
                event.rawText,
                config.excludedKeywords,
                pkg,
                config.customRegexRules,
                config.captureStrictness,
            )
        } else {
            looksLikePaymentText(
                event.rawText,
                config.captureStrictness,
                config.excludedKeywords,
                pkg,
                config.customRegexRules,
            )
        }
        if (!passedTextGate) {
            return false
        }
        val customHit = if (config.customRegexRules.isNotEmpty()) {
            val normalized = event.rawText.replace("\r\n", "\n").trim()
            matchCustomRegexRules(
                normalized,
                pkg,
                config.customRegexRules,
                config.captureStrictness,
            )
        } else {
            null
        }
        val decision = checkDuplicateOrSupersede(event, config.captureStrictness, customHit)
        if (decision.dropEvent) return false
        if (decision.cancelCaptureId != null) {
            suppressInFlightFallback(decision.cancelCaptureId)
            if (decision.removeOldPersisted) {
                removePersistedEvent(appContext, decision.cancelCaptureId)
            }
            AutoBillPromptNotifier.cancelCaptureNotification(appContext, decision.cancelCaptureId)
        }

        // Persist synchronously FIRST so background freezes or sudden process kills never drop bills.
        persistEvent(appContext, event)

        val dispatcher = liveCaptureDispatcher
        if (!isMainActivityInForeground() || dispatcher == null) {
            if (!decision.suppressNotification && config.promptMode != PROMPT_MODE_SILENT) {
                AutoBillPromptNotifier.postCaptureFallback(appContext, event)
            }
            return true
        }

        markCaptureInFlight(event.captureId, suppressFallback = decision.suppressNotification)
        val dispatched = try {
            dispatcher(appContext, event, LIVE_CAPTURE_ACK_TIMEOUT_MS)
        } catch (_: Throwable) {
            false
        }
        if (!dispatched) {
            onLiveCaptureRejectedOrTimedOut(appContext, event)
        }
        return true
    }

    internal data class DedupDecision(
        val dropEvent: Boolean = false,
        val cancelCaptureId: String? = null,
        val removeOldPersisted: Boolean = false,
        val suppressNotification: Boolean = false,
    )

    internal fun clearRecentFingerprintsForTesting() {
        synchronized(lock) {
            recentFingerprints.clear()
            inFlightCaptures.clear()
        }
    }

    private val DISCOUNT_CLUE_AMOUNT_REGEX = Regex(
        """(?:优惠|立减|随机立减|红包抵扣|[^\s，,。；;：:“”"''（）()【】\d]{0,6}(?:优惠券|代金券|消费券|立减券|折扣券|返现券|支付券|立减金(?!额)|消费金(?!额)|奖励金|福利金|鼓励金|津贴)(?:抵扣|立减|优惠|减免|直减)?)[：: \t]*[+-]?[¥￥]?[ \t]*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?)(?![\d.])[ \t]*元?""",
    )
    private val DETAIL_PAGE_TITLE_CUE_REGEX = Regex("""账单详情|交易详情|收款详情|红包详情|退款详情""")
    private val DETAIL_EXPLICIT_MERCHANT_CUE_REGEX = Regex(
        """(?:收款方|收款方全称|商户名称|商户全称|商户|对方账户|交易对象)[：:\s]+\S""",
    )
    private val DETAIL_ITEM_ONLY_CUE_REGEX = Regex(
        """(?:商品说明|商品名称|商品详情)[：:\s]+\S""",
    )

    private fun extractDiscountFormatted(sanitized: String): String? {
        val m = DISCOUNT_CLUE_AMOUNT_REGEX.find(sanitized) ?: return null
        return parsePositiveDecimalFormatted(m.groupValues.getOrNull(1))
    }

    internal data class StructuredEventAmounts(
        val netFormatted: String?,
        val grossFormatted: String?,
        val discountFormatted: String?,
        val candidateAmounts: Set<String>,
    )

    internal fun extractStructuredAmounts(
        text: String,
        strictness: String = lastKnownStrictness,
        packageName: String? = null,
        precomputedCustomHit: CustomRegexNativeHit? = null,
    ): StructuredEventAmounts {
        val normalized = text.replace("\r\n", "\n").trim()
        val sanitized = stripTrailingLoyaltyTail(normalized)
        val lines = sanitized.split('\n').map { it.trim() }.filter { it.isNotEmpty() }
        val out = LinkedHashSet<String>()
        val customHit = precomputedCustomHit
            ?: matchCustomRegexRules(normalized, packageName, lastKnownCustomRegexRules, strictness)
        if (customHit != null) {
            out.addAll(customHit.candidateAmounts)
            return StructuredEventAmounts(
                netFormatted = customHit.amountFormatted,
                grossFormatted = customHit.grossFormatted,
                discountFormatted = customHit.discountFormatted,
                candidateAmounts = out,
            )
        }

        val primary = if (lines.isNotEmpty()) {
            extractPrimaryAmount(sanitized, lines, strictness)
                ?: extractPrimaryAmount(sanitized, lines, STRICTNESS_RELAXED)
        } else {
            null
        }
        val rawDisc = extractDiscountFormatted(sanitized)
        var netFormatted: String? = primary?.formatted
        var grossFormatted: String? = primary?.formatted
        var discountFormatted: String? = null

        if (primary != null) {
            out.add(primary.formatted)
            if (rawDisc != null) {
                val primaryDec = BigDecimal(primary.formatted)
                val discDec = BigDecimal(rawDisc)
                val orderGrossDec = CUSTOM_ORDER_GROSS_LABEL_REGEX.find(sanitized)
                    ?.let { parsePositiveDecimalFormatted(it.groupValues.getOrNull(1)) }
                    ?.let { BigDecimal(it) }
                val netPaidDec = CUSTOM_NET_PAID_LABEL_REGEX.find(sanitized)
                    ?.let { parsePositiveDecimalFormatted(it.groupValues.getOrNull(1)) }
                    ?.let { BigDecimal(it) }
                if (orderGrossDec != null &&
                    netPaidDec != null &&
                    orderGrossDec > netPaidDec &&
                    (primaryDec.compareTo(netPaidDec) == 0 || primaryDec.compareTo(orderGrossDec) == 0) &&
                    discDec <= orderGrossDec.subtract(netPaidDec)
                ) {
                    val grossStr = orderGrossDec.setScale(2, RoundingMode.HALF_UP).toPlainString()
                    val netStr = netPaidDec.setScale(2, RoundingMode.HALF_UP).toPlainString()
                    val totalDiffStr = orderGrossDec.subtract(netPaidDec)
                        .setScale(2, RoundingMode.HALF_UP)
                        .toPlainString()
                    grossFormatted = grossStr
                    netFormatted = netStr
                    discountFormatted = totalDiffStr
                    out.add(grossStr)
                    out.add(netStr)
                } else if (orderGrossDec != null && orderGrossDec.compareTo(primaryDec.add(discDec)) == 0) {
                    val grossStr = orderGrossDec.setScale(2, RoundingMode.HALF_UP).toPlainString()
                    grossFormatted = grossStr
                    netFormatted = primary.formatted
                    discountFormatted = rawDisc
                    out.add(grossStr)
                } else if (netPaidDec != null && netPaidDec.compareTo(primaryDec) == 0) {
                    val upgradedGross = primaryDec.add(discDec).setScale(2, RoundingMode.HALF_UP)
                    if (upgradedGross <= MAX_AMOUNT_DECIMAL) {
                        val grossStr = upgradedGross.toPlainString()
                        grossFormatted = grossStr
                        out.add(grossStr)
                    }
                    netFormatted = primary.formatted
                    discountFormatted = rawDisc
                } else if (discDec < primaryDec) {
                    val netAfter = primaryDec.subtract(discDec).setScale(2, RoundingMode.HALF_UP)
                    val netStr = netAfter.toPlainString()
                    grossFormatted = primary.formatted
                    netFormatted = netStr
                    discountFormatted = rawDisc
                    out.add(netStr)
                } else if (discDec.compareTo(primaryDec) == 0) {
                    grossFormatted = primary.formatted
                    netFormatted = "0.00"
                    discountFormatted = rawDisc
                }
            }
        }

        val scrubbed = sanitized
            .replace(SCRUB_INTERFERENCE_REGEX, " ")
            .replace(SCRUB_SUFFIX_COUPON_REGEX, " ")
        for (match in CUSTOM_ORDER_GROSS_LABEL_REGEX.findAll(sanitized)) {
            parsePositiveDecimalFormatted(match.groupValues.getOrNull(1))?.let { out.add(it) }
        }
        for (match in EXPLICIT_ACTION_AMOUNT_REGEX.findAll(scrubbed)) {
            parsePositiveDecimalFormatted(match.groupValues.getOrNull(2))?.let { out.add(it) }
        }
        for (match in AMOUNT_BEFORE_ACTION_REGEX.findAll(scrubbed)) {
            parsePositiveDecimalFormatted(match.groupValues.getOrNull(2))?.let { out.add(it) }
        }
        for (match in AMOUNT_AFTER_SYMBOL.findAll(scrubbed)) {
            parsePositiveDecimalFormatted(match.groupValues.getOrNull(3))?.let { out.add(it) }
        }
        for (match in FOREIGN_CURRENCY_AMOUNT_REGEX.findAll(scrubbed)) {
            parsePositiveDecimalFormatted(match.groupValues.getOrNull(3))?.let { out.add(it) }
        }
        for (match in SIGNED_DECIMAL_AMOUNT_REGEX.findAll(scrubbed)) {
            parsePositiveDecimalFormatted(match.groupValues.getOrNull(2))?.let { out.add(it) }
        }
        for (match in AMOUNT_BEFORE_YUAN.findAll(scrubbed)) {
            parsePositiveDecimalFormatted(match.groupValues.getOrNull(1))?.let { out.add(it) }
        }
        return StructuredEventAmounts(
            netFormatted = netFormatted,
            grossFormatted = grossFormatted,
            discountFormatted = discountFormatted,
            candidateAmounts = out,
        )
    }

    private fun extractAmounts(
        text: String,
        strictness: String = lastKnownStrictness,
        packageName: String? = null,
        precomputedCustomHit: CustomRegexNativeHit? = null,
    ): Set<String> = extractStructuredAmounts(
        text,
        strictness,
        packageName,
        precomputedCustomHit,
    ).candidateAmounts

    private fun normalizeMerchantForDedup(raw: String): String {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || BARE_BANK_SENDER_TITLE_REGEX.matches(trimmed)) return ""
        val t = trimmed.lowercase(Locale.ROOT)
        if (t in setOf("", "商户", "消费", "支出", "收款", "收入", "转账", "微信", "微信支付", "支付宝", "云闪付", "数字人民币")) {
            return ""
        }
        return t
    }

    private fun areMerchantsCompatible(a: String, b: String): Boolean {
        val na = normalizeMerchantForDedup(a)
        val nb = normalizeMerchantForDedup(b)
        if (na.isEmpty() || nb.isEmpty()) return true
        return na == nb || na.contains(nb) || nb.contains(na)
    }

    private fun isItemOnlyDetailText(rawText: String): Boolean =
        DETAIL_PAGE_TITLE_CUE_REGEX.containsMatchIn(rawText) &&
            DETAIL_ITEM_ONLY_CUE_REGEX.containsMatchIn(rawText) &&
            !DETAIL_EXPLICIT_MERCHANT_CUE_REGEX.containsMatchIn(rawText)

    private fun areMerchantsCompatibleForSamePackage(
        merchantA: String,
        rawTextA: String,
        merchantB: String,
        rawTextB: String,
    ): Boolean {
        if (areMerchantsCompatible(merchantA, merchantB)) return true
        return isItemOnlyDetailText(rawTextA) || isItemOnlyDetailText(rawTextB)
    }

    private fun isGenericGatewayAccountHint(hint: String?): Boolean {
        val clean = hint?.trim()?.lowercase(Locale.ROOT).orEmpty()
        return clean.isEmpty() ||
            clean in setOf("零钱", "微信", "微信零钱", "微信支付", "支付宝", "余额", "账户余额", "默认")
    }

    private fun areStructuredAmountsSamePayment(
        fp: Fingerprint,
        incoming: StructuredEventAmounts,
    ): Boolean {
        val fpNet = fp.netAmount
        val inNet = incoming.netFormatted
        if (fpNet != null && inNet != null) {
            return fpNet == inNet
        }
        if (fp.discountAmount != null || incoming.discountFormatted != null) {
            return false
        }
        return incoming.candidateAmounts.isNotEmpty() &&
            fp.amounts.any { it in incoming.candidateAmounts }
    }

    private fun bringsSamePackageEnrichment(
        fp: Fingerprint,
        incomingAmounts: StructuredEventAmounts,
        incomingMerchant: String,
        incomingAccountHint: String?,
        incomingRawText: String,
    ): Boolean {
        if (incomingAmounts.discountFormatted != null &&
            (fp.discountAmount == null ||
                (incomingAmounts.grossFormatted != null && incomingAmounts.grossFormatted != fp.grossAmount))
        ) {
            return true
        }
        val normFpMerchant = normalizeMerchantForDedup(fp.merchant)
        val normInMerchant = normalizeMerchantForDedup(incomingMerchant)
        if (normInMerchant.isNotEmpty()) {
            if (normFpMerchant.isEmpty()) return true
            if (normInMerchant != normFpMerchant && normInMerchant.contains(normFpMerchant)) return true
            // Real notification store name arriving after item-only `商品说明` detail view:
            if (normInMerchant != normFpMerchant &&
                isItemOnlyDetailText(fp.rawText) &&
                !isItemOnlyDetailText(incomingRawText)
            ) {
                return true
            }
        }
        val cleanInAcc = incomingAccountHint?.trim().orEmpty()
        if (cleanInAcc.isNotEmpty() && !isGenericGatewayAccountHint(cleanInAcc)) {
            val cleanFpAcc = fp.accountHint?.trim().orEmpty()
            if (cleanFpAcc.isEmpty() || isGenericGatewayAccountHint(cleanFpAcc)) {
                return true
            }
        }
        return false
    }

    private fun mergeFingerprintCluesInPlace(
        fp: Fingerprint,
        incomingAmounts: StructuredEventAmounts,
        incomingMerchant: String,
        incomingAccountHint: String?,
        incomingRawText: String,
        incomingTextKey: String,
        now: Long,
    ) {
        fp.amounts.addAll(incomingAmounts.candidateAmounts)
        if (incomingAmounts.netFormatted != null && fp.netAmount == null) {
            fp.netAmount = incomingAmounts.netFormatted
        }
        if (incomingAmounts.discountFormatted != null) {
            fp.discountAmount = incomingAmounts.discountFormatted
            if (incomingAmounts.grossFormatted != null) {
                fp.grossAmount = incomingAmounts.grossFormatted
            }
        }
        val normFpMerchant = normalizeMerchantForDedup(fp.merchant)
        val normInMerchant = normalizeMerchantForDedup(incomingMerchant)
        if (normInMerchant.isNotEmpty()) {
            if (normFpMerchant.isEmpty() ||
                (normInMerchant != normFpMerchant && normInMerchant.contains(normFpMerchant)) ||
                (isItemOnlyDetailText(fp.rawText) && !isItemOnlyDetailText(incomingRawText))
            ) {
                fp.merchant = incomingMerchant
                fp.rawText = incomingRawText
            }
        }
        val cleanInAcc = incomingAccountHint?.trim().orEmpty()
        if (cleanInAcc.isNotEmpty() && !isGenericGatewayAccountHint(cleanInAcc)) {
            val cleanFpAcc = fp.accountHint?.trim().orEmpty()
            if (cleanFpAcc.isEmpty() || isGenericGatewayAccountHint(cleanFpAcc)) {
                fp.accountHint = cleanInAcc
            }
        }
        fp.seenTextKeys.add(incomingTextKey)
        fp.seenAtMs = now
    }

    private fun isGatewayApp(appName: String): Boolean =
        appName in setOf("微信", "支付宝", "云闪付", "抖音", "美团", "京东", "拼多多")

    private fun isBankOrSmsApp(pkg: String, appName: String): Boolean =
        pkg in BANK_APP_PACKAGES || pkg in SMS_APP_PACKAGES || appName == "短信" || appName.contains("银行")

    internal fun checkDuplicateOrSupersede(
        event: CapturedPaymentEvent,
        strictness: String,
        precomputedCustomHit: CustomRegexNativeHit? = null,
    ): DedupDecision {
        val now = event.capturedAtMs
        val normalizedRaw = event.rawText.replace("\r\n", "\n").trim()
        val preview = if (precomputedCustomHit != null) {
            NativeCapturePreview(
                appName = friendlyAppName(event.packageName.trim(), normalizedRaw),
                amountFormatted = precomputedCustomHit.amountFormatted,
                currencySymbol = precomputedCustomHit.currencySymbol,
                isIncome = precomputedCustomHit.isIncome,
                merchant = precomputedCustomHit.merchant,
            )
        } else {
            extractNativePreview(event)
        }
        val structuredAmounts = extractStructuredAmounts(
            event.rawText,
            strictness,
            event.packageName,
            precomputedCustomHit,
        )
        val accountHint = precomputedCustomHit?.accountHint
            ?: extractAccount1Preview(stripTrailingLoyaltyTail(normalizedRaw))
        val textKey = event.rawText.filterNot { it.isWhitespace() }
        synchronized(lock) {
            recentFingerprints.removeAll { kotlin.math.abs(now - it.seenAtMs) >= DEDUP_WINDOW_MS }
            for (fp in recentFingerprints) {
                if (fp.packageName == event.packageName && textKey in fp.seenTextKeys) {
                    fp.seenAtMs = now
                    return DedupDecision(dropEvent = true)
                }
                if (fp.isIncome != preview.isIncome) continue
                val samePkg = fp.packageName == event.packageName
                val merchantCompatible = if (samePkg) {
                    areMerchantsCompatibleForSamePackage(
                        fp.merchant,
                        fp.rawText,
                        preview.merchant,
                        normalizedRaw,
                    )
                } else {
                    areMerchantsCompatible(fp.merchant, preview.merchant)
                }
                if (!merchantCompatible) continue
                if (!areStructuredAmountsSamePayment(fp, structuredAmounts)) continue

                if (samePkg) {
                    // 1. Accessibility detail/checkout arriving after notification (or scrolling detail view):
                    //    forward silently once when carrying new discount/gross/merchant/card clues (`P1-2`),
                    //    and drop repeated scroll frames that bring no new clues.
                    if (event.channel == CHANNEL_ACCESSIBILITY) {
                        val enriches = bringsSamePackageEnrichment(
                            fp,
                            structuredAmounts,
                            preview.merchant,
                            accountHint,
                            normalizedRaw,
                        )
                        if (enriches) {
                            mergeFingerprintCluesInPlace(
                                fp,
                                structuredAmounts,
                                preview.merchant,
                                accountHint,
                                normalizedRaw,
                                textKey,
                                now,
                            )
                            return DedupDecision(suppressNotification = true)
                        }
                        fp.seenTextKeys.add(textKey)
                        fp.seenAtMs = now
                        return DedupDecision(dropEvent = true)
                    }

                    // 2. Notification arriving after accessibility checkout/detail (`fp.channel == accessibility`):
                    //    never delete a persisted rich accessibility event (`removeOldPersisted = false`).
                    if (fp.channel != event.channel && event.channel == CHANNEL_NOTIFICATION) {
                        val fpHasRicherClues =
                            (fp.discountAmount != null && structuredAmounts.discountFormatted == null) ||
                                (normalizeMerchantForDedup(fp.merchant).isNotEmpty() &&
                                    normalizeMerchantForDedup(preview.merchant).isEmpty()) ||
                                (!isGenericGatewayAccountHint(fp.accountHint) &&
                                    isGenericGatewayAccountHint(accountHint))
                        val notifBringsNewClues = bringsSamePackageEnrichment(
                            fp,
                            structuredAmounts,
                            preview.merchant,
                            accountHint,
                            normalizedRaw,
                        )
                        mergeFingerprintCluesInPlace(
                            fp,
                            structuredAmounts,
                            preview.merchant,
                            accountHint,
                            normalizedRaw,
                            textKey,
                            now,
                        )
                        if (fpHasRicherClues && !notifBringsNewClues) {
                            // Keep the richer accessibility event & its notification intact.
                            return DedupDecision(dropEvent = true)
                        }
                        val oldCaptureId = fp.captureId
                        fp.channel = CHANNEL_NOTIFICATION
                        fp.captureId = event.captureId
                        return DedupDecision(
                            cancelCaptureId = oldCaptureId,
                            removeOldPersisted = !fpHasRicherClues,
                        )
                    }

                    fp.seenTextKeys.add(textKey)
                    fp.seenAtMs = now
                    return DedupDecision(dropEvent = true)
                }

                val crossAppPair =
                    (isGatewayApp(fp.appName) && isBankOrSmsApp(event.packageName, preview.appName)) ||
                        (isBankOrSmsApp(fp.packageName, fp.appName) && isGatewayApp(preview.appName))
                if (crossAppPair && isGatewayApp(preview.appName) && !isGatewayApp(fp.appName)) {
                    // Richer gateway notification arrives after bank SMS: cancel the bank alert
                    // notification while keeping both persisted events so Dart fuses card + merchant.
                    val oldCaptureId = fp.captureId
                    mergeFingerprintCluesInPlace(
                        fp,
                        structuredAmounts,
                        preview.merchant,
                        accountHint,
                        normalizedRaw,
                        textKey,
                        now,
                    )
                    fp.captureId = event.captureId
                    return DedupDecision(
                        cancelCaptureId = oldCaptureId,
                        removeOldPersisted = false,
                    )
                } else if (crossAppPair) {
                    // Gateway arrived first, bank/SMS arrived second: persist silently without a 2nd
                    // notification so Dart fuses the bank card hint into the gateway draft.
                    mergeFingerprintCluesInPlace(
                        fp,
                        structuredAmounts,
                        preview.merchant,
                        accountHint,
                        normalizedRaw,
                        textKey,
                        now,
                    )
                    return DedupDecision(suppressNotification = true)
                }
            }
            recentFingerprints.add(
                Fingerprint(
                    packageName = event.packageName,
                    appName = preview.appName,
                    amounts = LinkedHashSet(structuredAmounts.candidateAmounts),
                    netAmount = structuredAmounts.netFormatted,
                    grossAmount = structuredAmounts.grossFormatted,
                    discountAmount = structuredAmounts.discountFormatted,
                    isIncome = preview.isIncome,
                    merchant = preview.merchant,
                    accountHint = accountHint,
                    rawText = normalizedRaw,
                    seenTextKeys = LinkedHashSet<String>().apply { add(textKey) },
                    channel = event.channel,
                    captureId = event.captureId,
                    seenAtMs = now,
                ),
            )
            return DedupDecision()
        }
    }

    fun persistEvent(context: Context, event: CapturedPaymentEvent) {
        val obj = JSONObject()
        obj.put("packageName", event.packageName)
        obj.put("rawText", event.rawText)
        obj.put("capturedAtMs", event.capturedAtMs)
        obj.put("captureId", event.captureId)
        if (event.channel != null) obj.put("channel", event.channel)
        synchronized(lock) {
            val p = prefs(context)
            val existing = parseArray(p.getString(KEY_CAPTURED_EVENTS, null))
            val cid = event.captureId.trim()
            val updated = JSONArray()
            var replaced = false
            for (i in 0 until existing.length()) {
                val item = existing.optJSONObject(i) ?: continue
                if (cid.isNotEmpty() && item.optString("captureId", "") == cid) {
                    if (!replaced) {
                        updated.put(obj)
                        replaced = true
                    }
                } else {
                    updated.put(item)
                }
            }
            if (!replaced) {
                updated.put(obj)
            }
            val trimmed = if (updated.length() > MAX_QUEUED) {
                val copy = JSONArray()
                for (i in updated.length() - MAX_QUEUED until updated.length()) {
                    copy.put(updated.get(i))
                }
                copy
            } else {
                updated
            }
            p.edit().putString(KEY_CAPTURED_EVENTS, trimmed.toString()).commit()
        }
    }

    internal fun markCaptureInFlight(captureId: String, suppressFallback: Boolean) {
        val cid = captureId.trim()
        if (cid.isEmpty()) return
        synchronized(lock) {
            inFlightCaptures[cid] = InFlightCaptureState(suppressFallback = suppressFallback)
        }
    }

    internal fun suppressInFlightFallback(captureId: String) {
        val cid = captureId.trim()
        if (cid.isEmpty()) return
        synchronized(lock) {
            inFlightCaptures[cid]?.suppressFallback = true
        }
    }

    private fun isEventPersistedLocked(context: Context, captureId: String): Boolean {
        val target = captureId.trim()
        if (target.isEmpty()) return false
        val raw = prefs(context).getString(KEY_CAPTURED_EVENTS, null) ?: return false
        val arr = parseArray(raw)
        for (i in 0 until arr.length()) {
            val obj = arr.optJSONObject(i) ?: continue
            if (obj.optString("captureId", "") == target) return true
        }
        return false
    }

    /**
     * Called when Dart finishes real SQLite ingestion and replies `true` to `onCapturedEvent`.
     * Removes ONLY [captureId] from native persistence and cancels any fallback notification
     * (including when a late Dart acknowledgement arrives after the 1.2s fallback timeout).
     */
    fun onLiveCaptureAcked(context: Context, captureId: String): Boolean {
        val appContext = context.applicationContext ?: context
        val target = captureId.trim()
        if (target.isEmpty()) return false
        var removedFromDisk = false
        synchronized(lock) {
            inFlightCaptures.remove(target)
            val p = prefs(appContext)
            val raw = p.getString(KEY_CAPTURED_EVENTS, null)
            if (!raw.isNullOrBlank()) {
                val arr = parseArray(raw)
                val kept = JSONArray()
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    if (obj.optString("captureId", "") == target) {
                        removedFromDisk = true
                    } else {
                        kept.put(obj)
                    }
                }
                if (removedFromDisk) {
                    if (kept.length() == 0) {
                        p.edit().remove(KEY_CAPTURED_EVENTS).commit()
                    } else {
                        p.edit().putString(KEY_CAPTURED_EVENTS, kept.toString()).commit()
                    }
                }
            }
        }
        AutoBillPromptNotifier.cancelCaptureNotification(appContext, target)
        return removedFromDisk
    }

    /**
     * Called when Dart rejects live delivery (`false` due to AppLock / startup sync / background),
     * errors, detaches, or fails to acknowledge within [LIVE_CAPTURE_ACK_TIMEOUT_MS] (`1.2s`).
     * Keeps [event] safely persisted on disk and immediately posts [AutoBillPromptNotifier.postCaptureFallback].
     */
    fun onLiveCaptureRejectedOrTimedOut(context: Context, event: CapturedPaymentEvent) {
        val appContext = context.applicationContext ?: context
        val cid = event.captureId.trim()
        var shouldNotify = false
        synchronized(lock) {
            val state = if (cid.isNotEmpty()) inFlightCaptures.remove(cid) else null
            if (state == null) return
            if (!state.suppressFallback && isEventPersistedLocked(appContext, cid)) {
                shouldNotify = true
            }
        }
        if (shouldNotify) {
            val cfg = loadConfig(appContext)
            if (cfg.promptMode != PROMPT_MODE_SILENT) {
                AutoBillPromptNotifier.postCaptureFallback(appContext, event)
            }
        }
    }

    /** Removes a single cold-background captured event by [captureId] (1-tap notification ignore). */
    fun removePersistedEvent(context: Context, captureId: String): Boolean {
        val target = captureId.trim()
        if (target.isEmpty()) return false
        loadConfig(context)
        synchronized(lock) {
            val p = prefs(context)
            val raw = p.getString(KEY_CAPTURED_EVENTS, null) ?: return false
            val arr = parseArray(raw)
            var targetAtMs = 0L
            var targetPkg = ""
            var targetTxt = ""
            var targetStructured: StructuredEventAmounts? = null
            var targetPreview: NativeCapturePreview? = null
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                if (obj.optString("captureId", "") == target) {
                    targetAtMs = obj.optLong("capturedAtMs", 0L)
                    targetTxt = obj.optString("rawText", "")
                    targetPkg = obj.optString("packageName", "")
                    targetStructured = extractStructuredAmounts(
                        targetTxt,
                        lastKnownStrictness,
                        targetPkg,
                    )
                    targetPreview = extractNativePreview(
                        CapturedPaymentEvent(targetPkg, targetTxt, targetAtMs, captureId = target),
                    )
                    break
                }
            }
            val kept = JSONArray()
            var removed = false
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val id = obj.optString("captureId", "")
                if (id == target) {
                    removed = true
                    continue
                }
                if (targetPreview != null && targetStructured != null) {
                    val otherAt = obj.optLong("capturedAtMs", 0L)
                    if (kotlin.math.abs(otherAt - targetAtMs) < DEDUP_WINDOW_MS) {
                        val otherTxt = obj.optString("rawText", "")
                        val otherPkg = obj.optString("packageName", "")
                        val otherStructured = extractStructuredAmounts(
                            otherTxt,
                            lastKnownStrictness,
                            otherPkg,
                        )
                        val otherPreview = extractNativePreview(
                            CapturedPaymentEvent(otherPkg, otherTxt, otherAt, captureId = id),
                        )
                        val merchOk = if (otherPkg == targetPkg) {
                            areMerchantsCompatibleForSamePackage(
                                otherPreview.merchant,
                                otherTxt,
                                targetPreview.merchant,
                                targetTxt,
                            )
                        } else {
                            areMerchantsCompatible(otherPreview.merchant, targetPreview.merchant)
                        }
                        val netMatches = targetStructured.netFormatted != null &&
                            targetStructured.netFormatted == otherStructured.netFormatted
                        if (otherPreview.isIncome == targetPreview.isIncome &&
                            merchOk &&
                            netMatches
                        ) {
                            removed = true
                            continue
                        }
                    }
                }
                kept.put(obj)
            }
            if (removed) {
                if (kept.length() == 0) {
                    p.edit().remove(KEY_CAPTURED_EVENTS).commit()
                } else {
                    p.edit().putString(KEY_CAPTURED_EVENTS, kept.toString()).commit()
                }
            }
            return removed
        }
    }

    fun consumePersistedEvents(context: Context): List<CapturedPaymentEvent> {
        val consumedObjs = ArrayList<JSONObject>()
        synchronized(lock) {
            val p = prefs(context)
            val raw = p.getString(KEY_CAPTURED_EVENTS, null) ?: return emptyList()
            val arr = parseArray(raw)
            val stillInFlight = JSONArray()
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val cid = obj.optString("captureId", "").trim()
                if (cid.isNotEmpty() && inFlightCaptures.containsKey(cid)) {
                    stillInFlight.put(obj)
                } else {
                    consumedObjs.add(obj)
                }
            }
            if (stillInFlight.length() == 0) {
                p.edit().remove(KEY_CAPTURED_EVENTS).commit()
            } else {
                p.edit().putString(KEY_CAPTURED_EVENTS, stillInFlight.toString()).commit()
            }
        }
        val out = ArrayList<CapturedPaymentEvent>(consumedObjs.size)
        for (obj in consumedObjs) {
            val text = obj.optString("rawText", "").trim()
            if (text.isEmpty()) continue
            val pkg = obj.optString("packageName", "").trim()
            val capturedAtMs = obj.optLong("capturedAtMs", 0L)
            val captureId = obj.optString("captureId", "").trim().ifEmpty {
                CapturedPaymentEvent.generateCaptureId(pkg, capturedAtMs)
            }
            out.add(
                CapturedPaymentEvent(
                    packageName = pkg,
                    rawText = text,
                    capturedAtMs = capturedAtMs,
                    channel = if (obj.has("channel")) obj.optString("channel") else null,
                    captureId = captureId,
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
