package com.tallyisle.app

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var reminderChannel: MethodChannel? = null
    private var fileBridge: FileBridge? = null
    private var biometricBridge: BiometricBridge? = null
    private var automationBridge: AutomationBridge? = null
    private var speechBridge: SpeechBridge? = null
    private var pendingLaunchRoute: String? = null
    private var pendingPermissionResult: MethodChannel.Result? = null

    private fun ensureAutomationBridge(): AutomationBridge =
        automationBridge ?: AutomationBridge(this).also { automationBridge = it }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        ReminderNativeScheduler.ensureNotificationChannel(this)
        cancelNotificationFromIntentIfNeeded(intent)
        val bridge = ensureAutomationBridge()
        val handledDeepLink = bridge.captureIntent(
            intent,
            notifyFlutter = false,
        )
        val isReplay = savedInstanceState != null ||
            (intent?.flags ?: 0) and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        if (isReplay) {
            // Never replay a share / shortcut payload from a restored or recents-launched task.
            intent?.takeIf { AutoBillIntentCapture.isCapturable(it) }
                ?.let { AutoBillIntentCapture.clearHandled(it) }
        } else {
            bridge.captureExternalIntent(intent, notifyFlutter = false)
        }
        if (handledDeepLink) {
            intent?.removeExtra(ReminderNativeScheduler.EXTRA_LAUNCH_ROUTE)
        } else {
            captureLaunchRoute(intent, notifyFlutter = false)
        }
    }

    override fun onNewIntent(intent: Intent) {
        // Capture (and strip) `tallyisle://` data and share / shortcut payloads *before* the
        // Flutter embedding can route them to GoRouter.
        cancelNotificationFromIntentIfNeeded(intent)
        val bridge = ensureAutomationBridge()
        val handledDeepLink = bridge.captureIntent(
            intent,
            notifyFlutter = true,
        )
        bridge.captureExternalIntent(intent, notifyFlutter = true)
        super.onNewIntent(intent)
        setIntent(intent)
        if (handledDeepLink) {
            intent.removeExtra(ReminderNativeScheduler.EXTRA_LAUNCH_ROUTE)
        } else {
            captureLaunchRoute(intent, notifyFlutter = true)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        val channel = MethodChannel(
            messenger,
            ReminderNativeScheduler.CHANNEL_NAME,
        )
        channel.setMethodCallHandler(::handleMethodCall)
        reminderChannel = channel

        val bridge = fileBridge ?: FileBridge(this).also { fileBridge = it }
        bridge.attach(messenger)

        val bio = biometricBridge ?: BiometricBridge(this).also { biometricBridge = it }
        bio.attach(messenger)

        val speech = speechBridge ?: SpeechBridge(this).also { speechBridge = it }
        speech.attach(messenger)

        ensureAutomationBridge().attach(messenger)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        reminderChannel?.setMethodCallHandler(null)
        reminderChannel = null
        fileBridge?.detach()
        biometricBridge?.detach()
        speechBridge?.detach()
        automationBridge?.detach()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        fileBridge?.shutdown()
        fileBridge = null
        biometricBridge?.shutdown()
        biometricBridge = null
        speechBridge?.shutdown()
        speechBridge = null
        automationBridge?.detach()
        automationBridge = null
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (fileBridge?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (ReminderNativeScheduler.handleCommonMethodCall(this, call, result)) {
            return
        }
        when (call.method) {
            "requestPermission" -> {
                handleRequestPermission(result)
            }
            "consumePendingLaunchRoute" -> {
                val route = pendingLaunchRoute ?: readPersistedLaunchRoute()
                pendingLaunchRoute = null
                clearPersistedLaunchRoute()
                result.success(route)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleRequestPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(ReminderNativeScheduler.areNotificationsEnabled(this))
            return
        }
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(ReminderNativeScheduler.areNotificationsEnabled(this))
            return
        }
        pendingPermissionResult?.success(false)
        pendingPermissionResult = result
        requestPermissions(
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQUEST_CODE_POST_NOTIFICATIONS,
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (speechBridge?.onRequestPermissionsResult(requestCode, permissions, grantResults) == true) {
            return
        }
        if (requestCode == REQUEST_CODE_POST_NOTIFICATIONS) {
            val callback = pendingPermissionResult
            pendingPermissionResult = null
            callback?.success(ReminderNativeScheduler.areNotificationsEnabled(this))
        }
    }

    private fun cancelNotificationFromIntentIfNeeded(incomingIntent: Intent?) {
        if (incomingIntent == null) return
        if (incomingIntent.hasExtra(AutoBillPromptNotifier.EXTRA_NOTIFICATION_ID)) {
            val notifId = incomingIntent.getIntExtra(
                AutoBillPromptNotifier.EXTRA_NOTIFICATION_ID,
                0,
            )
            incomingIntent.removeExtra(AutoBillPromptNotifier.EXTRA_NOTIFICATION_ID)
            AutoBillPromptNotifier.cancel(this, notifId)
        }
    }

    private fun persistLaunchRoute(route: String) {
        getSharedPreferences(LAUNCH_PREFS_NAME, MODE_PRIVATE)
            .edit()
            .putString(KEY_PENDING_LAUNCH_ROUTE, route)
            .apply()
    }

    private fun readPersistedLaunchRoute(): String? =
        getSharedPreferences(LAUNCH_PREFS_NAME, MODE_PRIVATE)
            .getString(KEY_PENDING_LAUNCH_ROUTE, null)
            ?.takeIf { it.isNotBlank() }

    private fun clearPersistedLaunchRoute() {
        getSharedPreferences(LAUNCH_PREFS_NAME, MODE_PRIVATE)
            .edit()
            .remove(KEY_PENDING_LAUNCH_ROUTE)
            .apply()
    }

    private fun captureLaunchRoute(incomingIntent: Intent?, notifyFlutter: Boolean) {
        val route = incomingIntent?.getStringExtra(ReminderNativeScheduler.EXTRA_LAUNCH_ROUTE)
        if (route.isNullOrBlank()) return
        incomingIntent.removeExtra(ReminderNativeScheduler.EXTRA_LAUNCH_ROUTE)
        pendingLaunchRoute = route
        persistLaunchRoute(route)

        val channel = reminderChannel
        if (notifyFlutter && channel != null) {
            channel.invokeMethod(
                "onLaunchRoute",
                route,
                object : MethodChannel.Result {
                    override fun success(handled: Any?) {
                        if (handled == true) {
                            if (pendingLaunchRoute == route) {
                                pendingLaunchRoute = null
                            }
                            if (readPersistedLaunchRoute() == route) {
                                clearPersistedLaunchRoute()
                            }
                        }
                    }

                    override fun error(code: String, message: String?, details: Any?) {}

                    override fun notImplemented() {}
                },
            )
        }
    }

    companion object {
        private const val REQUEST_CODE_POST_NOTIFICATIONS = 4032
        private const val LAUNCH_PREFS_NAME = "tallyisle_launch_route_prefs"
        private const val KEY_PENDING_LAUNCH_ROUTE = "pending_launch_route"
    }
}
