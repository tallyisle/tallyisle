package com.tallyisle.app

import android.Manifest
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.util.Calendar
import java.util.Locale

data class PersistedReminder(
    val id: Int,
    val hour: Int,
    val minute: Int,
    val title: String,
    val body: String,
    val route: String,
    val kind: String = ReminderNativeScheduler.KIND_DAILY,
    val year: Int? = null,
    val month: Int? = null,
    val day: Int? = null,
    val fireAtEpochMs: Long? = null,
    val weekdays: List<Int> = ReminderNativeScheduler.ALL_WEEKDAYS,
)

object ReminderNativeScheduler {
    const val CHANNEL_NAME = "com.tallyisle/reminders"
    const val NOTIFICATION_CHANNEL_ID = "bookkeeping_reminder"
    const val NOTIFICATION_CHANNEL_NAME = "记账提醒"
    const val DEFAULT_REMINDER_TIP = "是时候来记账啦！"
    const val DEFAULT_LAUNCH_ROUTE = "/record/new"
    val ALL_WEEKDAYS: List<Int> = listOf(1, 2, 3, 4, 5, 6, 7)

    const val KIND_DAILY = "daily"
    const val KIND_ONCE = "once"

    const val ACTION_FIRE_REMINDER = "com.tallyisle.app.ACTION_FIRE_REMINDER"
    const val EXTRA_REMINDER_ID = "com.tallyisle.app.extra.REMINDER_ID"
    const val EXTRA_SCHEDULED_AT = "com.tallyisle.app.extra.SCHEDULED_AT"
    const val EXTRA_LAUNCH_ROUTE = "com.tallyisle.app.extra.LAUNCH_ROUTE"

    private const val PREFS_NAME = "tallyisle_reminders"
    private const val KEY_REMINDERS_JSON = "reminders_json"

    // Allow delayed one-shot alarms (e.g. device powered off at 09:00 and booted later the same day)
    // to deliver within a 12-hour grace window before expiring silently.
    private const val ONCE_GRACE_WINDOW_MS = 12L * 60L * 60L * 1000L

    fun ensureNotificationChannel(context: Context) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            NOTIFICATION_CHANNEL_ID,
            NOTIFICATION_CHANNEL_NAME,
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "每日记账与账务到期提醒"
        }
        manager.createNotificationChannel(channel)
    }

    fun normalizeWeekdays(raw: Any?): List<Int> {
        val out = LinkedHashSet<Int>()
        when (raw) {
            is List<*> -> {
                for (entry in raw) {
                    val day = (entry as? Number)?.toInt() ?: continue
                    if (day in 1..7) out.add(day)
                }
            }
            is JSONArray -> {
                for (i in 0 until raw.length()) {
                    val day = raw.optInt(i, -1)
                    if (day in 1..7) out.add(day)
                }
            }
        }
        return if (out.isEmpty()) ALL_WEEKDAYS else out.sorted()
    }

    fun parseIncomingReminders(rawList: List<Map<String, Any?>>): List<PersistedReminder> =
        rawList.mapNotNull { map ->
            val id = (map["id"] as? Number)?.toInt() ?: return@mapNotNull null
            val rawKind = (map["kind"] as? String)?.trim()?.lowercase(Locale.ROOT)
            val kind = if (rawKind == KIND_ONCE) KIND_ONCE else KIND_DAILY
            val hour = ((map["hour"] as? Number)?.toInt() ?: 20).coerceIn(0, 23)
            val minute = ((map["minute"] as? Number)?.toInt() ?: 0).coerceIn(0, 59)
            val title = (map["title"] as? String)?.takeIf { it.isNotBlank() }
                ?: DEFAULT_REMINDER_TIP
            val body = (map["body"] as? String).orEmpty()
            val route = (map["route"] as? String)?.takeIf { it.isNotBlank() }
                ?: DEFAULT_LAUNCH_ROUTE
            val year = (map["year"] as? Number)?.toInt()
            val month = (map["month"] as? Number)?.toInt()
            val day = (map["day"] as? Number)?.toInt()
            val weekdays = normalizeWeekdays(map["weekdays"])
            val rawFireAt = (map["fireAtEpochMs"] as? Number)?.toLong()
            val resolvedFireAt = rawFireAt ?: if (
                kind == KIND_ONCE && year != null && month != null && day != null
            ) {
                computeCalendarEpochMillis(year, month, day, hour, minute)
            } else {
                null
            }
            PersistedReminder(
                id = id,
                kind = kind,
                hour = hour,
                minute = minute,
                title = title,
                body = body,
                route = route,
                year = year,
                month = month,
                day = day,
                fireAtEpochMs = resolvedFireAt,
                weekdays = weekdays,
            )
        }

    /**
     * Handles platform-independent `com.tallyisle/reminders` method calls that do not
     * require Activity runtime permission state (`syncReminders`, `cancelReminder`,
     * `cancelAll`, `areNotificationsEnabled`, `openNotificationSettings`,
     * `getDeliveryDiagnostics`, `openExactAlarmSettings`,
     * `openBatteryOptimizationSettings`, `openAutostartSettings`).
     *
     * Returns `true` if handled, `false` if the caller (`MainActivity`) should handle it.
     */
    fun handleCommonMethodCall(
        context: Context,
        call: MethodCall,
        result: MethodChannel.Result,
    ): Boolean {
        when (call.method) {
            "syncReminders" -> {
                val rawList = call.argument<List<Map<String, Any?>>>("reminders").orEmpty()
                syncReminders(context, parseIncomingReminders(rawList))
                result.success(null)
                return true
            }
            "cancelReminder" -> {
                val id = call.argument<Number>("id")?.toInt()
                if (id != null) {
                    cancelReminder(context, id)
                }
                result.success(null)
                return true
            }
            "cancelAll" -> {
                cancelAll(context)
                result.success(null)
                return true
            }
            "areNotificationsEnabled" -> {
                result.success(areNotificationsEnabled(context))
                return true
            }
            "openNotificationSettings" -> {
                openNotificationSettings(context)
                result.success(null)
                return true
            }
            "getDeliveryDiagnostics" -> {
                result.success(getDeliveryDiagnostics(context))
                return true
            }
            "openExactAlarmSettings" -> {
                openExactAlarmSettings(context)
                result.success(null)
                return true
            }
            "openBatteryOptimizationSettings" -> {
                openBatteryOptimizationSettings(context)
                result.success(null)
                return true
            }
            "openAutostartSettings" -> {
                openAutostartSettings(context)
                result.success(null)
                return true
            }
            else -> return false
        }
    }

    fun syncReminders(context: Context, reminders: List<PersistedReminder>) {
        val appContext = context.applicationContext
        ensureNotificationChannel(appContext)
        val alarmManager = appContext.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val now = System.currentTimeMillis()

        val activeReminders = reminders.filter { reminder ->
            if (reminder.kind == KIND_ONCE) {
                val fireAt = resolveOnceTriggerMillis(reminder)
                fireAt != null && fireAt > now
            } else {
                true
            }
        }

        val previous = loadPersistedReminders(appContext)
        val incomingIds = activeReminders.map { it.id }.toSet()
        for (old in previous) {
            if (old.id !in incomingIds) {
                cancelAlarmOnly(appContext, alarmManager, old.id)
            }
        }

        savePersistedReminders(appContext, activeReminders)
        for (reminder in activeReminders) {
            scheduleSingleAlarm(appContext, alarmManager, reminder, now)
        }
    }

    fun cancelReminder(context: Context, id: Int) {
        val appContext = context.applicationContext
        val alarmManager = appContext.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        cancelAlarmOnly(appContext, alarmManager, id)
        val remaining = loadPersistedReminders(appContext).filter { it.id != id }
        savePersistedReminders(appContext, remaining)
    }

    fun cancelAll(context: Context) {
        val appContext = context.applicationContext
        val alarmManager = appContext.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val previous = loadPersistedReminders(appContext)
        for (item in previous) {
            cancelAlarmOnly(appContext, alarmManager, item.id)
        }
        savePersistedReminders(appContext, emptyList())
    }

    fun rescheduleFromPrefs(context: Context) {
        val appContext = context.applicationContext
        ensureNotificationChannel(appContext)
        val persisted = loadPersistedReminders(appContext)
        if (persisted.isEmpty()) return
        val alarmManager = appContext.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val now = System.currentTimeMillis()
        val surviving = ArrayList<PersistedReminder>(persisted.size)

        for (reminder in persisted) {
            if (reminder.kind == KIND_ONCE) {
                val target = resolveOnceTriggerMillis(reminder)
                if (target == null || now - target > ONCE_GRACE_WINDOW_MS) {
                    cancelAlarmOnly(appContext, alarmManager, reminder.id)
                    continue
                }
            }
            surviving.add(reminder)
            scheduleSingleAlarm(appContext, alarmManager, reminder, now)
        }

        if (surviving.size != persisted.size) {
            savePersistedReminders(appContext, surviving)
        }
    }

    fun onAlarmFired(context: Context, reminderId: Int, scheduledAtMillis: Long) {
        val appContext = context.applicationContext
        val alarmManager = appContext.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val persisted = loadPersistedReminders(appContext)
        val reminder = persisted.firstOrNull { it.id == reminderId }
        if (reminder == null) {
            cancelAlarmOnly(appContext, alarmManager, reminderId)
            return
        }

        val now = System.currentTimeMillis()
        if (reminder.kind == KIND_ONCE) {
            cancelAlarmOnly(appContext, alarmManager, reminderId)
            savePersistedReminders(appContext, persisted.filter { it.id != reminderId })
            val target = resolveOnceTriggerMillis(reminder) ?: scheduledAtMillis
            if (target > 0L && now - target > ONCE_GRACE_WINDOW_MS) {
                return
            }
        } else {
            val referenceNow = maxOf(now, scheduledAtMillis)
            scheduleSingleAlarm(appContext, alarmManager, reminder, referenceNow)
        }

        ensureNotificationChannel(appContext)
        if (!areNotificationsEnabled(appContext)) return

        val route = reminder.route.ifBlank { DEFAULT_LAUNCH_ROUTE }
        val tapIntent = Intent(appContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_SINGLE_TOP
            data = Uri.parse("tallyisle://reminder-open/${reminder.id}")
            putExtra(EXTRA_LAUNCH_ROUTE, route)
        }
        val contentIntent = PendingIntent.getActivity(
            appContext,
            reminder.id,
            tapIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val smallIcon = appContext.applicationInfo.icon.takeIf { it != 0 }
            ?: android.R.drawable.ic_popup_reminder
        val title = reminder.title.ifBlank { DEFAULT_REMINDER_TIP }
        val body = reminder.body.ifBlank { "点击查看详情" }

        val notification = Notification.Builder(appContext, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(smallIcon)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setContentIntent(contentIntent)
            .setAutoCancel(true)
            .setCategory(Notification.CATEGORY_REMINDER)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .build()

        val notificationManager =
            appContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        try {
            notificationManager.notify(reminder.id, notification)
        } catch (_: SecurityException) {
            // Permission may be revoked concurrently on Android 13+.
        }
    }

    fun areNotificationsEnabled(context: Context): Boolean {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (!manager.areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED
            ) {
                return false
            }
        }
        val channel = manager.getNotificationChannel(NOTIFICATION_CHANNEL_ID)
        if (channel != null && channel.importance == NotificationManager.IMPORTANCE_NONE) {
            return false
        }
        return true
    }

    fun canScheduleExactAlarms(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        val alarmManager = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        return alarmManager.canScheduleExactAlarms()
    }

    fun isIgnoringBatteryOptimizations(context: Context): Boolean {
        val powerManager = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
            ?: return true
        return try {
            powerManager.isIgnoringBatteryOptimizations(context.packageName)
        } catch (_: Exception) {
            true
        }
    }

    fun getDeliveryDiagnostics(context: Context): Map<String, Any> = mapOf(
        "notificationsEnabled" to areNotificationsEnabled(context),
        "exactAlarmGranted" to canScheduleExactAlarms(context),
        "ignoringBatteryOptimizations" to isIgnoringBatteryOptimizations(context),
        "canOpenOemAutostart" to isKnownOemAutostartDevice(),
        "isSandboxedLinux" to false,
        "agentReminderDenied" to false,
    )

    fun openNotificationSettings(context: Context) {
        val settingsIntent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
            putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (!tryStartActivity(context, settingsIntent)) {
            openAppDetailsSettings(context)
        }
    }

    fun openExactAlarmSettings(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val exactWithPkg = Intent(
                Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM,
                Uri.fromParts("package", context.packageName, null),
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            if (tryStartActivity(context, exactWithPkg)) return

            val exactGeneric = Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            if (tryStartActivity(context, exactGeneric)) return
        }
        openAppDetailsSettings(context)
    }

    fun openBatteryOptimizationSettings(context: Context) {
        val batteryListIntent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        if (tryStartActivity(context, batteryListIntent)) return
        openAppDetailsSettings(context)
    }

    fun openAutostartSettings(context: Context) {
        for (candidate in buildOemAutostartIntents(context)) {
            if (tryStartActivity(context, candidate)) return
        }
        openAppDetailsSettings(context)
    }

    private fun openAppDetailsSettings(context: Context) {
        val fallback = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.fromParts("package", context.packageName, null),
        ).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        tryStartActivity(context, fallback)
    }

    private fun tryStartActivity(context: Context, intent: Intent): Boolean =
        try {
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }

    private fun isKnownOemAutostartDevice(): Boolean {
        val token = "${Build.MANUFACTURER} ${Build.BRAND}".lowercase(Locale.ROOT)
        return listOf(
            "xiaomi",
            "redmi",
            "poco",
            "oppo",
            "realme",
            "oneplus",
            "vivo",
            "iqoo",
            "huawei",
            "honor",
            "samsung",
            "meizu",
            "asus",
            "lenovo",
        ).any { token.contains(it) }
    }

    private fun buildOemAutostartIntents(context: Context): List<Intent> {
        val token = "${Build.MANUFACTURER} ${Build.BRAND}".lowercase(Locale.ROOT)
        val components = ArrayList<ComponentName>()

        when {
            token.contains("xiaomi") || token.contains("redmi") || token.contains("poco") -> {
                components.add(
                    ComponentName(
                        "com.miui.securitycenter",
                        "com.miui.permcenter.autostart.AutoStartManagementActivity",
                    ),
                )
            }
            token.contains("oppo") || token.contains("realme") || token.contains("oneplus") -> {
                components.add(
                    ComponentName(
                        "com.oplus.safecenter",
                        "com.oplus.safecenter.startupapp.StartupAppListActivity",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.coloros.safecenter",
                        "com.coloros.safecenter.startupapp.StartupAppListActivity",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.coloros.safecenter",
                        "com.coloros.safecenter.permission.startup.StartupAppListActivity",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.oppo.safe",
                        "com.oppo.safe.permission.startup.StartupAppListActivity",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.oneplus.security",
                        "com.oneplus.security.chainlaunch.view.ChainLaunchAppListActivity",
                    ),
                )
            }
            token.contains("vivo") || token.contains("iqoo") -> {
                components.add(
                    ComponentName(
                        "com.vivo.permissionmanager",
                        "com.vivo.permissionmanager.activity.BgStartUpManagerActivity",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.iqoo.secure",
                        "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.iqoo.secure",
                        "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity",
                    ),
                )
            }
            token.contains("huawei") -> {
                components.add(
                    ComponentName(
                        "com.huawei.systemmanager",
                        "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.huawei.systemmanager",
                        "com.huawei.systemmanager.optimize.process.ProtectActivity",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.huawei.systemmanager",
                        "com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity",
                    ),
                )
            }
            token.contains("honor") -> {
                components.add(
                    ComponentName(
                        "com.hihonor.systemmanager",
                        "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.hihonor.systemmanager",
                        "com.hihonor.systemmanager.optimize.process.ProtectActivity",
                    ),
                )
            }
            token.contains("samsung") -> {
                components.add(
                    ComponentName(
                        "com.samsung.android.lool",
                        "com.samsung.android.sm.battery.ui.BatteryActivity",
                    ),
                )
                components.add(
                    ComponentName(
                        "com.samsung.android.sm",
                        "com.samsung.android.sm.battery.ui.BatteryActivity",
                    ),
                )
            }
        }

        val intents = ArrayList<Intent>(components.size + 2)
        if (token.contains("xiaomi") || token.contains("redmi") || token.contains("poco")) {
            intents.add(
                Intent("miui.intent.action.OP_AUTO_START").apply {
                    addCategory(Intent.CATEGORY_DEFAULT)
                    putExtra("package_name", context.packageName)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                },
            )
        }
        for (component in components) {
            intents.add(
                Intent().apply {
                    this.component = component
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                },
            )
        }
        return intents
    }

    fun computeNextTriggerMillis(
        hour: Int,
        minute: Int,
        referenceNowMillis: Long = System.currentTimeMillis(),
        weekdays: List<Int> = ALL_WEEKDAYS,
    ): Long {
        val clampedHour = hour.coerceIn(0, 23)
        val clampedMinute = minute.coerceIn(0, 59)
        val allowedDays = normalizeWeekdays(weekdays).toSet()
        val baseCal = Calendar.getInstance().apply {
            timeInMillis = referenceNowMillis
            set(Calendar.HOUR_OF_DAY, clampedHour)
            set(Calendar.MINUTE, clampedMinute)
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
        }
        for (offset in 0..7) {
            val candidate = (baseCal.clone() as Calendar).apply {
                if (offset > 0) {
                    add(Calendar.DAY_OF_YEAR, offset)
                }
                set(Calendar.HOUR_OF_DAY, clampedHour)
                set(Calendar.MINUTE, clampedMinute)
                set(Calendar.SECOND, 0)
                set(Calendar.MILLISECOND, 0)
            }
            if (candidate.timeInMillis <= referenceNowMillis) continue
            val isoWeekday = calendarDayOfWeekToIso(candidate.get(Calendar.DAY_OF_WEEK))
            if (isoWeekday in allowedDays) {
                return candidate.timeInMillis
            }
        }
        baseCal.add(Calendar.DAY_OF_YEAR, 7)
        return baseCal.timeInMillis
    }

    private fun calendarDayOfWeekToIso(dayOfWeek: Int): Int = when (dayOfWeek) {
        Calendar.MONDAY -> 1
        Calendar.TUESDAY -> 2
        Calendar.WEDNESDAY -> 3
        Calendar.THURSDAY -> 4
        Calendar.FRIDAY -> 5
        Calendar.SATURDAY -> 6
        Calendar.SUNDAY -> 7
        else -> 1
    }

    private fun computeCalendarEpochMillis(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
    ): Long {
        val cal = Calendar.getInstance().apply {
            set(Calendar.YEAR, year)
            set(Calendar.MONTH, (month - 1).coerceIn(0, 11))
            set(Calendar.DAY_OF_MONTH, day.coerceIn(1, 31))
            set(Calendar.HOUR_OF_DAY, hour.coerceIn(0, 23))
            set(Calendar.MINUTE, minute.coerceIn(0, 59))
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
        }
        return cal.timeInMillis
    }

    private fun resolveOnceTriggerMillis(reminder: PersistedReminder): Long? {
        val explicit = reminder.fireAtEpochMs
        if (explicit != null && explicit > 0L) return explicit
        val y = reminder.year
        val m = reminder.month
        val d = reminder.day
        if (y != null && m != null && d != null) {
            return computeCalendarEpochMillis(y, m, d, reminder.hour, reminder.minute)
        }
        return null
    }

    private fun scheduleSingleAlarm(
        context: Context,
        alarmManager: AlarmManager,
        reminder: PersistedReminder,
        referenceNowMillis: Long,
    ) {
        val triggerAt = if (reminder.kind == KIND_ONCE) {
            val onceAt = resolveOnceTriggerMillis(reminder) ?: return
            maxOf(onceAt, referenceNowMillis + 1000L)
        } else {
            computeNextTriggerMillis(
                reminder.hour,
                reminder.minute,
                referenceNowMillis,
                reminder.weekdays,
            )
        }

        val alarmIntent = buildAlarmIntent(context, reminder.id).apply {
            putExtra(EXTRA_REMINDER_ID, reminder.id)
            putExtra(EXTRA_SCHEDULED_AT, triggerAt)
        }
        val pendingIntent = PendingIntent.getBroadcast(
            context,
            reminder.id,
            alarmIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            if (alarmManager.canScheduleExactAlarms()) {
                try {
                    alarmManager.setExactAndAllowWhileIdle(
                        AlarmManager.RTC_WAKEUP,
                        triggerAt,
                        pendingIntent,
                    )
                    return
                } catch (_: SecurityException) {
                    // Fall through to inexact scheduling when exact alarm permission is absent.
                }
            }
            alarmManager.setAndAllowWhileIdle(
                AlarmManager.RTC_WAKEUP,
                triggerAt,
                pendingIntent,
            )
        } else {
            try {
                alarmManager.setExactAndAllowWhileIdle(
                    AlarmManager.RTC_WAKEUP,
                    triggerAt,
                    pendingIntent,
                )
            } catch (_: SecurityException) {
                alarmManager.setAndAllowWhileIdle(
                    AlarmManager.RTC_WAKEUP,
                    triggerAt,
                    pendingIntent,
                )
            }
        }
    }

    private fun cancelAlarmOnly(context: Context, alarmManager: AlarmManager, id: Int) {
        val existing = PendingIntent.getBroadcast(
            context,
            id,
            buildAlarmIntent(context, id),
            PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
        )
        if (existing != null) {
            alarmManager.cancel(existing)
            existing.cancel()
        }
    }

    private fun buildAlarmIntent(context: Context, id: Int): Intent =
        Intent(context, ReminderAlarmReceiver::class.java).apply {
            action = ACTION_FIRE_REMINDER
            data = Uri.parse("tallyisle://reminder/$id")
        }

    private fun loadPersistedReminders(context: Context): List<PersistedReminder> {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY_REMINDERS_JSON, null) ?: return emptyList()
        return try {
            val arr = JSONArray(raw)
            buildList(arr.length()) {
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val id = obj.optInt("id", -1)
                    if (id < 0) continue
                    val rawKind = obj.optString("kind", KIND_DAILY).lowercase(Locale.ROOT)
                    val kind = if (rawKind == KIND_ONCE) KIND_ONCE else KIND_DAILY
                    val year = if (obj.has("year")) obj.optInt("year") else null
                    val month = if (obj.has("month")) obj.optInt("month") else null
                    val day = if (obj.has("day")) obj.optInt("day") else null
                    val fireAt = if (obj.has("fireAtEpochMs")) obj.optLong("fireAtEpochMs") else null
                    val weekdays = normalizeWeekdays(obj.optJSONArray("weekdays"))
                    add(
                        PersistedReminder(
                            id = id,
                            kind = kind,
                            hour = obj.optInt("hour", 20).coerceIn(0, 23),
                            minute = obj.optInt("minute", 0).coerceIn(0, 59),
                            title = obj.optString("title", DEFAULT_REMINDER_TIP),
                            body = obj.optString("body", ""),
                            route = obj.optString("route", DEFAULT_LAUNCH_ROUTE),
                            year = year,
                            month = month,
                            day = day,
                            fireAtEpochMs = fireAt,
                            weekdays = weekdays,
                        ),
                    )
                }
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun savePersistedReminders(context: Context, reminders: List<PersistedReminder>) {
        val arr = JSONArray()
        for (r in reminders) {
            val weekdaysArr = JSONArray()
            for (d in normalizeWeekdays(r.weekdays)) {
                weekdaysArr.put(d)
            }
            val obj = JSONObject().apply {
                put("id", r.id)
                put("kind", r.kind)
                put("hour", r.hour)
                put("minute", r.minute)
                put("title", r.title)
                put("body", r.body)
                put("route", r.route)
                put("weekdays", weekdaysArr)
                if (r.year != null) put("year", r.year)
                if (r.month != null) put("month", r.month)
                if (r.day != null) put("day", r.day)
                if (r.fireAtEpochMs != null) put("fireAtEpochMs", r.fireAtEpochMs)
            }
            arr.put(obj)
        }
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_REMINDERS_JSON, arr.toString())
            .commit()
    }
}
