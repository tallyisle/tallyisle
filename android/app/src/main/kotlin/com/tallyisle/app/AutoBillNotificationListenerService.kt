package com.tallyisle.app

import android.app.Notification
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification

/**
 * Primary (recommended) background capture channel: reads the visible text of payment, bank and
 * SMS app notifications (`channel = "notification"`) strictly on this device and forwards it to
 * the shared [AutoBillNativeInbox]. Nothing is uploaded.
 */
class AutoBillNotificationListenerService : NotificationListenerService() {
    override fun onListenerConnected() {
        super.onListenerConnected()
        activeInstance = this
        listenerConnected = true
        lastRebindAttemptNano = null
    }

    override fun onListenerDisconnected() {
        if (activeInstance === this) {
            activeInstance = null
        }
        listenerConnected = false
        lastRebindAttemptNano = null
        super.onListenerDisconnected()
        val ctx = applicationContext ?: this
        if (isListenerEnabled(ctx)) {
            requestRebindSafely(ctx)
        }
    }

    override fun onDestroy() {
        if (activeInstance === this) {
            activeInstance = null
            listenerConnected = false
        }
        super.onDestroy()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        listenerConnected = true
        val pkg = sbn.packageName?.trim().orEmpty()
        if (pkg.isEmpty() || pkg == packageName) return
        val notification = sbn.notification ?: return
        if (sbn.isOngoing) return
        if (notification.flags and (
                Notification.FLAG_ONGOING_EVENT or Notification.FLAG_FOREGROUND_SERVICE
            ) != 0
        ) {
            return
        }
        if ((notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0 &&
            shouldSkipGroupSummaryNotification(
                flags = notification.flags,
                hasActiveChildren = hasActiveGroupChildren(sbn),
                textLinesCount = countNotificationTextLines(notification),
            )
        ) {
            return
        }
        val ctx = applicationContext ?: this
        val config = AutoBillNativeInbox.loadConfig(ctx)
        if (!config.enableNotificationCapture) return
        val monitoredBuiltIn = pkg in SUPPORTED_PACKAGES && pkg in config.monitoredPackages
        val unlistedCustomAllowed = pkg !in SUPPORTED_PACKAGES &&
            AutoBillNativeInbox.canInspectUnlistedPackage(pkg, config)
        if (!monitoredBuiltIn && !unlistedCustomAllowed) return

        val lines = extractNotificationLines(notification)
        if (lines.isEmpty()) return

        AutoBillNativeInbox.ingestCaptured(
            ctx,
            CapturedPaymentEvent(
                packageName = pkg,
                rawText = lines.joinToString("\n"),
                capturedAtMs = System.currentTimeMillis(),
                channel = AutoBillNativeInbox.CHANNEL_NOTIFICATION,
            ),
        )
    }

    private fun hasActiveGroupChildren(summarySbn: StatusBarNotification): Boolean {
        val pkg = summarySbn.packageName ?: return false
        val groupKey = summarySbn.groupKey ?: return false
        val active = try {
            activeNotifications
        } catch (_: Throwable) {
            null
        } ?: return false
        for (other in active) {
            if (other == null || other.key == summarySbn.key) continue
            if (other.packageName != pkg || other.groupKey != groupKey) continue
            val otherFlags = other.notification?.flags ?: 0
            if ((otherFlags and Notification.FLAG_GROUP_SUMMARY) == 0) {
                return true
            }
        }
        return false
    }

    companion object {
        val SUPPORTED_PACKAGES: Set<String> = AutoBillNativeInbox.ALL_SUPPORTED_PACKAGES
        internal const val FLAG_AUTOGROUP_SUMMARY_COMPAT = 0x00000400
        private const val REBIND_COOLDOWN_NS = 2_000_000_000L

        @Volatile
        private var activeInstance: AutoBillNotificationListenerService? = null

        @Volatile
        private var listenerConnected: Boolean = false

        @Volatile
        private var lastRebindAttemptNano: Long? = null

        val isListenerConnected: Boolean
            get() = listenerConnected

        internal fun setListenerConnectedForTesting(connected: Boolean) {
            listenerConnected = connected
            lastRebindAttemptNano = null
        }

        internal var enabledCheckerForTesting: ((Context) -> Boolean)? = null

        internal var rebindInvoker: (ComponentName) -> Unit = { component ->
            requestRebind(component)
        }

        internal data class ExtractedMessage(
            val sender: String,
            val text: String,
            val timeMs: Long = 0L,
        )

        internal fun shouldSkipGroupSummaryNotification(
            flags: Int,
            hasActiveChildren: Boolean,
            textLinesCount: Int,
        ): Boolean {
            if ((flags and Notification.FLAG_GROUP_SUMMARY) == 0) return false
            if ((flags and FLAG_AUTOGROUP_SUMMARY_COMPAT) != 0) return true
            if (hasActiveChildren) return true
            return textLinesCount > 1
        }

        internal fun countNotificationTextLines(notification: Notification): Int {
            val extras = notification.extras ?: return 0
            return try {
                val arr = extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)
                if (arr != null) {
                    arr.count { !it?.toString()?.trim().isNullOrEmpty() }
                } else {
                    extras.getCharSequenceArrayList(Notification.EXTRA_TEXT_LINES)
                        ?.count { !it?.toString()?.trim().isNullOrEmpty() } ?: 0
                }
            } catch (_: Throwable) {
                0
            }
        }

        private fun stripTrailingEllipsis(raw: String): String =
            raw.trim().trimEnd('.', '…').trim()

        internal fun isTruncatedPreviewOf(collapsed: String, expanded: String): Boolean {
            val c = collapsed.trim()
            val e = expanded.trim()
            if (c.isEmpty()) return true
            if (e.isEmpty()) return false
            if (e == c || e.contains(c)) return true
            val stem = stripTrailingEllipsis(c)
            return stem.isNotEmpty() && e.startsWith(stem)
        }

        private fun addNotificationText(out: LinkedHashSet<String>, raw: CharSequence?) {
            val value = raw?.toString()?.trim().orEmpty()
            if (value.isNotEmpty()) {
                out.add(value)
            }
        }

        internal fun mergeExtractedNotificationFields(
            title: CharSequence? = null,
            titleBig: CharSequence? = null,
            text: CharSequence? = null,
            bigText: CharSequence? = null,
            subText: CharSequence? = null,
            summaryText: CharSequence? = null,
            textLines: Iterable<CharSequence?>? = null,
            messages: List<ExtractedMessage>? = null,
            tickerText: CharSequence? = null,
        ): List<String> {
            val lines = LinkedHashSet<String>()
            val titleStr = title?.toString()?.trim().orEmpty()
            val titleBigStr = titleBig?.toString()?.trim().orEmpty()
            if (titleBigStr.isNotEmpty() && isTruncatedPreviewOf(titleStr, titleBigStr)) {
                addNotificationText(lines, titleBigStr)
            } else {
                addNotificationText(lines, titleStr)
                addNotificationText(lines, titleBigStr)
            }

            // Emit untruncated `EXTRA_BIG_TEXT` ahead of `EXTRA_TEXT` and suppress collapsed
            // `EXTRA_TEXT` stems so mid-number collapsed previews never corrupt amounts.
            val textStr = text?.toString()?.trim().orEmpty()
            val bigTextStr = bigText?.toString()?.trim().orEmpty()
            if (bigTextStr.isNotEmpty()) {
                addNotificationText(lines, bigTextStr)
                if (!isTruncatedPreviewOf(textStr, bigTextStr)) {
                    addNotificationText(lines, textStr)
                }
            } else {
                addNotificationText(lines, textStr)
            }

            addNotificationText(lines, subText)
            addNotificationText(lines, summaryText)
            if (textLines != null) {
                for (item in textLines) {
                    addNotificationText(lines, item)
                }
            }
            if (!messages.isNullOrEmpty()) {
                val maxTime = messages.maxOf { it.timeMs }
                if (maxTime > 0L) {
                    for (msg in messages) {
                        if (msg.timeMs != maxTime) continue
                        addNotificationText(lines, msg.sender)
                        addNotificationText(lines, msg.text)
                    }
                } else {
                    val latest = messages.last()
                    addNotificationText(lines, latest.sender)
                    addNotificationText(lines, latest.text)
                }
            }
            val tickerStr = tickerText?.toString()?.trim().orEmpty()
            if (tickerStr.isNotEmpty() &&
                lines.none { existing -> isTruncatedPreviewOf(tickerStr, existing) }
            ) {
                addNotificationText(lines, tickerStr)
            }
            return lines.toList()
        }

        /**
         * Extracts visible notification lines across standard, `BigTextStyle`, `InboxStyle`,
         * `MessagingStyle` (`EXTRA_MESSAGES`) and legacy `tickerText` payloads.
         */
        internal fun extractNotificationLines(notification: Notification): List<String> {
            var title: CharSequence? = null
            var titleBig: CharSequence? = null
            var text: CharSequence? = null
            var bigText: CharSequence? = null
            var subText: CharSequence? = null
            var summaryText: CharSequence? = null
            val textLinesList = ArrayList<CharSequence?>()
            val extractedMessages = ArrayList<ExtractedMessage>()

            val extras = notification.extras
            if (extras != null) {
                try { title = extras.getCharSequence(Notification.EXTRA_TITLE) } catch (_: Throwable) {}
                try { titleBig = extras.getCharSequence(Notification.EXTRA_TITLE_BIG) } catch (_: Throwable) {}
                try { text = extras.getCharSequence(Notification.EXTRA_TEXT) } catch (_: Throwable) {}
                try { bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT) } catch (_: Throwable) {}
                try { subText = extras.getCharSequence(Notification.EXTRA_SUB_TEXT) } catch (_: Throwable) {}
                try { summaryText = extras.getCharSequence(Notification.EXTRA_SUMMARY_TEXT) } catch (_: Throwable) {}

                try {
                    val arr = extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)
                    if (arr != null) {
                        textLinesList.addAll(arr)
                    } else {
                        val list = extras.getCharSequenceArrayList(Notification.EXTRA_TEXT_LINES)
                        if (list != null) {
                            textLinesList.addAll(list)
                        }
                    }
                } catch (_: Throwable) {
                }

                try {
                    @Suppress("DEPRECATION")
                    val rawMessages: Array<*>? =
                        extras.getParcelableArray(Notification.EXTRA_MESSAGES)
                    if (rawMessages != null) {
                        for (entry in rawMessages) {
                            val msgBundle = entry as? Bundle ?: continue
                            var sender =
                                msgBundle.getCharSequence("sender")?.toString()?.trim().orEmpty()
                            if (sender.isEmpty() &&
                                Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
                            ) {
                                @Suppress("DEPRECATION")
                                val person =
                                    msgBundle.getParcelable<android.app.Person>("sender_person")
                                sender = person?.name?.toString()?.trim().orEmpty()
                            }
                            val msgText =
                                msgBundle.getCharSequence("text")?.toString()?.trim().orEmpty()
                            if (sender.isEmpty() && msgText.isEmpty()) continue
                            val timeMs = if (msgBundle.containsKey("time")) {
                                msgBundle.getLong("time", 0L)
                            } else {
                                0L
                            }
                            extractedMessages.add(
                                ExtractedMessage(
                                    sender = sender,
                                    text = msgText,
                                    timeMs = timeMs,
                                ),
                            )
                        }
                    }
                } catch (_: Throwable) {
                }
            }

            return mergeExtractedNotificationFields(
                title = title,
                titleBig = titleBig,
                text = text,
                bigText = bigText,
                subText = subText,
                summaryText = summaryText,
                textLines = textLinesList,
                messages = extractedMessages,
                tickerText = notification.tickerText,
            )
        }

        fun componentName(context: Context): ComponentName {
            val appContext = context.applicationContext ?: context
            return ComponentName(
                appContext.packageName,
                AutoBillNotificationListenerService::class.java.name,
            )
        }

        fun isListenerEnabled(context: Context): Boolean {
            val appContext = context.applicationContext ?: context
            enabledCheckerForTesting?.let { return it(appContext) }
            val raw = try {
                Settings.Secure.getString(
                    appContext.contentResolver,
                    "enabled_notification_listeners",
                )
            } catch (_: Exception) {
                null
            } ?: return false
            val expected = componentName(appContext)
            for (token in raw.split(':')) {
                val trimmed = token.trim()
                if (trimmed.isEmpty()) continue
                if (ComponentName.unflattenFromString(trimmed) == expected) return true
            }
            return false
        }

        /**
         * Self-heals unbound notification listener state after app updates (`MY_PACKAGE_REPLACED`),
         * reboots, or OEM background kills whenever the user switch is enabled in system settings.
         */
        fun ensureConnectedIfEnabled(context: Context): Boolean {
            val appContext = context.applicationContext ?: context
            if (!isListenerEnabled(appContext)) return false
            if (listenerConnected) return false
            val nowNano = System.nanoTime()
            val prevNano = lastRebindAttemptNano
            if (prevNano != null && nowNano - prevNano in 0L until REBIND_COOLDOWN_NS) {
                return false
            }
            lastRebindAttemptNano = nowNano
            return requestRebindSafely(appContext)
        }

        internal fun requestRebindSafely(context: Context): Boolean {
            val appContext = context.applicationContext ?: context
            val cn = componentName(appContext)
            try {
                val pm = appContext.packageManager
                if (pm != null) {
                    val state = pm.getComponentEnabledSetting(cn)
                    if (state == PackageManager.COMPONENT_ENABLED_STATE_DISABLED ||
                        state == PackageManager.COMPONENT_ENABLED_STATE_DISABLED_USER
                    ) {
                        pm.setComponentEnabledSetting(
                            cn,
                            PackageManager.COMPONENT_ENABLED_STATE_ENABLED,
                            PackageManager.DONT_KILL_APP,
                        )
                    }
                }
            } catch (_: Throwable) {
                // Keep going if OEM PackageManager rejects component state query.
            }
            return try {
                rebindInvoker(cn)
                true
            } catch (_: Throwable) {
                false
            }
        }
    }
}
