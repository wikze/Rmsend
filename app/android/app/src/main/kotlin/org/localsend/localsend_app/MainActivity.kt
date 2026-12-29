package org.localsend.localsend_app

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.Cursor
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.Settings
import android.webkit.MimeTypeMap
import android.widget.Toast
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone


private const val CHANNEL = "org.localsend.localsend_app/localsend"
private const val REQUEST_CODE_PICK_DIRECTORY = 1
private const val REQUEST_CODE_PICK_DIRECTORY_PATH = 2
private const val REQUEST_CODE_PICK_FILE = 3
private const val REQUEST_CODE_LOCAL_NETWORK = 4
private const val REQUEST_CODE_POST_NOTIFICATIONS = 5
private const val REQUEST_CODE_SCAN_QR = 6
private const val REQUEST_CODE_SHIZUKU = 7
private const val MESSAGE_NOTIFICATION_CHANNEL_ID = "rmsend_messages"
private const val QUICK_PUSH_NOTIFICATION_CHANNEL_ID = "rmsend_quick_push"
private const val QUICK_PUSH_NOTIFICATION_ID = 9001
private const val TRANSFER_LIVE_NOTIFICATION_CHANNEL_ID = "rmsend_transfer_live"

// Not available as a constant in compileSdk 36.
private const val PERMISSION_ACCESS_LOCAL_NETWORK = "android.permission.ACCESS_LOCAL_NETWORK"
private const val API_LEVEL_ANDROID_17 = 37

class MainActivity : FlutterActivity() {
    private var pendingResult: MethodChannel.Result? = null
    private var pendingPermissionResult: MethodChannel.Result? = null
    private var pendingInstallApkPath: String? = null

    /// share_handler drops share intents arriving via onNewIntent while the Dart side
    /// is not subscribed to its media stream yet, which happens when this singleTask
    /// activity is relaunched into an existing task while the app is still starting.
    /// Hold such intents back until Dart reports readiness ("shareIntentReady"), then
    /// replay them through the regular plugin path.
    private val pendingShareIntents = mutableListOf<Intent>()
    private var shareIntentReady = false

    override fun onNewIntent(intent: Intent) {
        if (!shareIntentReady && (intent.action == Intent.ACTION_SEND || intent.action == Intent.ACTION_SEND_MULTIPLE)) {
            pendingShareIntents.add(intent)
            return
        }
        super.onNewIntent(intent)
    }

    private fun onShareIntentReady() {
        shareIntentReady = true
        val pending = pendingShareIntents.toList()
        pendingShareIntents.clear()
        for (intent in pending) {
            super.onNewIntent(intent)
        }
    }

    // Overriding the static methods we need from the Java class, as described
    // in the documentation of `FlutterActivity.NewEngineIntentBuilder`
    companion object {
        @Volatile
        private var activeChannel: MethodChannel? = null

        @Volatile
        private var pendingQuickPushClipboard: String? = null

        fun deliverQuickPushClipboard(context: Context, text: String) {
            val channel = activeChannel
            if (channel != null) {
                Handler(Looper.getMainLooper()).post {
                    channel.invokeMethod("onQuickPushClipboard", text)
                }
            } else {
                pendingQuickPushClipboard = text
                val launchIntent = createDefaultIntent(context).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(launchIntent)
            }
        }

        fun deliverBackgroundClipboard(text: String) {
            val channel = activeChannel ?: return
            Handler(Looper.getMainLooper()).post {
                channel.invokeMethod("onBackgroundClipboardChanged", text)
            }
        }

        fun deliverIncomingTransferAction(context: Context, sessionId: String, action: String, notificationId: Int) {
            val channel = activeChannel
            if (channel != null) {
                Handler(Looper.getMainLooper()).post {
                    channel.invokeMethod(
                        "onIncomingTransferAction",
                        mapOf(
                            "sessionId" to sessionId,
                            "action" to action,
                            "notificationId" to notificationId,
                        ),
                    )
                }
            } else if (action == "accept") {
                val launchIntent = createDefaultIntent(context).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                }
                context.startActivity(launchIntent)
            }
        }

        fun withNewEngine(): NewEngineIntentBuilder {
            return NewEngineIntentBuilder(MainActivity::class.java)
        }

        fun createDefaultIntent(launchContext: Context): Intent {
            return withNewEngine().build(launchContext)
        }
    }

    private var currentMethodChannel: MethodChannel? = null

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        ShizukuClipboardMonitor.stop()
        if (activeChannel === currentMethodChannel) {
            activeChannel = null
        }
        currentMethodChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL
        )
        currentMethodChannel = channel
        activeChannel = channel
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "pickDirectory" -> {
                    pendingResult = result
                    openDirectoryPicker(onlyPath = false)
                }

                "pickFiles" -> {
                    pendingResult = result
                    openFilePicker()
                }

                "pickDirectoryPath" -> {
                    pendingResult = result
                    openDirectoryPicker(onlyPath = true)
                }

                "createDirectory" -> handleCreateDirectory(call, result)

                "getFileDescriptor" -> handleGetFileDescriptor(call, result)

                "createFile" -> handleCreateFile(call, result)

                "openFileForWriting" -> handleOpenFileForWriting(call, result)

                "deleteContentUri" -> handleDeleteContentUri(call, result)

                "scanFile" -> handleScanFile(call, result)

                "openContentUri" -> {
                    val uriStr = call.argument<String>("uri")
                    if (uriStr == null) {
                        result.error("INVALID_ARGUMENT", "Missing uri", null)
                    } else {
                        try {
                            result.success(openUri(context, uriStr))
                        } catch (e: Exception) {
                            result.error("OPEN_URI_FAILED", e.message ?: "Failed to open URI", null)
                        }
                    }
                }

                "openGallery" -> {
                    openGallery()
                    result.success(null)
                }

                "shareIntentReady" -> {
                    onShareIntentReady()
                    result.success(null)
                }

                "isAnimationsEnabled" -> {
                    result.success(isAnimationsEnabled())
                }

                "getDownloadsDirectory" -> {
                    result.success(getDownloadsDirectory())
                }

                "requestLocalNetworkPermission" -> {
                    if (hasLocalNetworkPermission()) {
                        result.success(true)
                    } else {
                        pendingPermissionResult = result
                        requestPermissions(arrayOf(PERMISSION_ACCESS_LOCAL_NETWORK), REQUEST_CODE_LOCAL_NETWORK)
                    }
                }

                "requestNotificationPermission" -> {
                    if (hasNotificationPermission()) {
                        result.success(true)
                    } else {
                        pendingPermissionResult = result
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_CODE_POST_NOTIFICATIONS)
                    }
                }

                "showMessageNotification" -> handleShowMessageNotification(call, result)

                "showTransferLiveNotification" -> handleShowTransferLiveNotification(call, result)

                "cancelTransferLiveNotification" -> handleCancelTransferLiveNotification(call, result)

                "setQuickPushNotification" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    result.success(updateQuickPushNotification(enabled))
                }

                "consumePendingQuickPushClipboard" -> {
                    val pending = pendingQuickPushClipboard
                    pendingQuickPushClipboard = null
                    result.success(pending)
                }

                "showToast" -> {
                    val message = call.argument<String>("message")
                    if (!message.isNullOrEmpty()) {
                        Toast.makeText(applicationContext, message, Toast.LENGTH_SHORT).show()
                    }
                    result.success(null)
                }

                "getShizukuStatus" -> {
                    result.success(ShizukuClipboardMonitor.getStatus(applicationContext))
                }

                "requestShizukuPermission" -> {
                    ShizukuClipboardMonitor.requestPermission(REQUEST_CODE_SHIZUKU) { granted ->
                        Handler(Looper.getMainLooper()).post {
                            result.success(granted)
                        }
                    }
                }

                "setShizukuClipboardMonitor" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    if (enabled) {
                        val started = ShizukuClipboardMonitor.start(applicationContext) { text ->
                            deliverBackgroundClipboard(text)
                        }
                        result.success(started)
                    } else {
                        ShizukuClipboardMonitor.stop()
                        result.success(true)
                    }
                }

                "markNativeClipboardKnown" -> {
                    val text = call.argument<String>("text")
                    if (text != null) {
                        ShizukuClipboardMonitor.markKnownText(text)
                    }
                    result.success(null)
                }

                "openShizukuApp" -> {
                    val intent = packageManager.getLaunchIntentForPackage("moe.shizuku.privileged.api")
                    if (intent != null) {
                        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(intent)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }

                "openBatteryOptimizationSettings" -> {
                    try {
                        val intent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                    } catch (_: Exception) {
                        val fallback = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                            data = Uri.parse("package:$packageName")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(fallback)
                    }
                    result.success(true)
                }

                "openNotificationSettings" -> result.success(openAppNotificationSettings())
                "openAutoStartSettings" -> result.success(openHyperOsAutoStartSettings())
                "openBatterySettings" -> result.success(openHyperOsBatterySettings())

                "scanQrCode" -> {
                    pendingResult = result
                    startActivityForResult(Intent(this, QrScannerActivity::class.java), REQUEST_CODE_SCAN_QR)
                }

                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrBlank()) {
                        result.success("missing_path")
                        return@setMethodCallHandler
                    }
                    val file = File(path)
                    if (!file.exists()) {
                        result.success("missing_file")
                        return@setMethodCallHandler
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                        pendingInstallApkPath = path
                        val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        Toast.makeText(applicationContext, "请开启允许安装未知应用，返回后将自动继续更新", Toast.LENGTH_LONG).show()
                        startActivity(intent)
                        result.success("permission_required")
                    } else {
                        result.success(launchApkInstaller(file))
                    }
                }

                else -> result.notImplemented()
            }
        }
    }

    override fun onResume() {
        super.onResume()
        val path = pendingInstallApkPath ?: return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O || packageManager.canRequestPackageInstalls()) {
            pendingInstallApkPath = null
            val file = File(path)
            if (file.exists()) {
                launchApkInstaller(file)
            }
        }
    }

    private fun launchApkInstaller(file: File): String {
        return try {
            val uri = FileProvider.getUriForFile(this, "$packageName.rmsend_updater", file)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            "started"
        } catch (e: Exception) {
            Toast.makeText(applicationContext, "无法调起安装器：${e.message}", Toast.LENGTH_LONG).show()
            "error"
        }
    }

    /// Android 17+ gates local network access behind a runtime permission; older versions grant it implicitly.
    private fun hasLocalNetworkPermission(): Boolean {
        if (Build.VERSION.SDK_INT < API_LEVEL_ANDROID_17) {
            return true
        }
        return checkSelfPermission(PERMISSION_ACCESS_LOCAL_NETWORK) == PackageManager.PERMISSION_GRANTED
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQUEST_CODE_LOCAL_NETWORK || requestCode == REQUEST_CODE_POST_NOTIFICATIONS) {
            pendingPermissionResult?.success(grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED)
            pendingPermissionResult = null
        }
    }

    private fun hasNotificationPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return true
        }
        return checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
    }

    private fun openAppDetailsSettings(): Boolean {
        return try {
            startActivity(
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.parse("package:$packageName")
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            )
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun openAppNotificationSettings(): Boolean {
        return try {
            startActivity(
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                    putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            )
            true
        } catch (_: Exception) {
            openAppDetailsSettings()
        }
    }

    private fun launchFirstAvailable(intents: List<Intent>): Boolean {
        for (intent in intents) {
            try {
                startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                return true
            } catch (_: Exception) {
                // Try the next documented/known HyperOS entry, then app details.
            }
        }
        return false
    }

    private fun openHyperOsAutoStartSettings(): Boolean {
        val candidates = listOf(
            Intent("miui.intent.action.OP_AUTO_START"),
            Intent().setComponent(
                ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity")
            ),
            Intent().setComponent(
                ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartActivity")
            ),
        )
        return launchFirstAvailable(candidates) || openAppDetailsSettings()
    }

    private fun openHyperOsBatterySettings(): Boolean {
        val candidates = listOf(
            Intent("miui.intent.action.POWER_SETTINGS"),
            Intent("miui.intent.action.BATTERY_SETTINGS"),
        )
        return launchFirstAvailable(candidates) || openAppDetailsSettings()
    }

    private fun handleShowMessageNotification(call: MethodCall, result: MethodChannel.Result) {
        if (!hasNotificationPermission()) {
            result.success(false)
            return
        }

        val title = call.argument<String>("title") ?: "Rmsend"
        val body = call.argument<String>("body") ?: ""
        val copyText = call.argument<String>("copyText") ?: body
        val notificationId = call.argument<Int>("notificationId") ?: ((System.currentTimeMillis() and 0x7fffffffL).toInt())

        val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                MESSAGE_NOTIFICATION_CHANNEL_ID,
                "Rmsend 消息与剪贴板",
                NotificationManager.IMPORTANCE_HIGH,
            )
            notificationManager.createNotificationChannel(channel)
        }

        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPendingIntent = PendingIntent.getActivity(
            this,
            notificationId,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val copyIntent = Intent(this, CopyTextReceiver::class.java).apply {
            action = CopyTextReceiver.ACTION_COPY_TEXT
            putExtra(CopyTextReceiver.EXTRA_TEXT, copyText)
            putExtra(CopyTextReceiver.EXTRA_NOTIFICATION_ID, notificationId)
        }
        val copyPendingIntent = PendingIntent.getBroadcast(
            this,
            notificationId,
            copyIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, MESSAGE_NOTIFICATION_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val copyAction = Notification.Action.Builder(
            null,
            "复制",
            copyPendingIntent,
        ).build()

        val notification = builder
            .setSmallIcon(R.mipmap.ic_launcher_quicktile_foreground)
            .setColor(0xFF00897B.toInt())
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setContentIntent(openPendingIntent)
            .addAction(copyAction)
            .build()

        notificationManager.notify(notificationId, notification)
        result.success(true)
    }

    private fun handleShowTransferLiveNotification(call: MethodCall, result: MethodChannel.Result) {
        if (!hasNotificationPermission()) {
            result.success(false)
            return
        }

        val notificationId = call.argument<Int>("notificationId") ?: run {
            result.success(false)
            return
        }
        val sessionId = call.argument<String>("sessionId") ?: ""
        val phase = call.argument<String>("phase") ?: "waiting"
        val title = call.argument<String>("title") ?: "Rmsend"
        val body = call.argument<String>("body") ?: ""
        val shortText = call.argument<String>("shortText")
        val progress = call.argument<Int>("progress")
        val showActions = call.argument<Boolean>("showActions") ?: false

        val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                TRANSFER_LIVE_NOTIFICATION_CHANNEL_ID,
                "文件接收与实时进度",
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            }
            notificationManager.createNotificationChannel(channel)
        }

        val isOngoing = phase == "waiting" || phase == "progress"

        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPendingIntent = PendingIntent.getActivity(
            this,
            notificationId,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, TRANSFER_LIVE_NOTIFICATION_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        builder
            .setSmallIcon(R.mipmap.ic_launcher_quicktile_foreground)
            .setColor(0xFF00897B.toInt())
            .setContentTitle(title)
            .setContentText(body)
            .setOngoing(isOngoing)
            .setOnlyAlertOnce(phase == "progress")
            .setAutoCancel(!isOngoing)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setCategory(if (phase == "waiting") Notification.CATEGORY_EVENT else Notification.CATEGORY_PROGRESS)
            .setContentIntent(openPendingIntent)

        when (phase) {
            "waiting" -> {
                builder.setStyle(Notification.BigTextStyle().bigText(body))
                if (showActions && sessionId.isNotEmpty()) {
                    val baseReq = (notificationId and 0x3fffffff) * 2
                    val acceptIntent = Intent(this, TransferActionReceiver::class.java).apply {
                        action = TransferActionReceiver.ACTION_ACCEPT_TRANSFER
                        putExtra(TransferActionReceiver.EXTRA_SESSION_ID, sessionId)
                        putExtra(TransferActionReceiver.EXTRA_NOTIFICATION_ID, notificationId)
                    }
                    val acceptPendingIntent = PendingIntent.getBroadcast(
                        this,
                        baseReq,
                        acceptIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    )
                    val declineIntent = Intent(this, TransferActionReceiver::class.java).apply {
                        action = TransferActionReceiver.ACTION_DECLINE_TRANSFER
                        putExtra(TransferActionReceiver.EXTRA_SESSION_ID, sessionId)
                        putExtra(TransferActionReceiver.EXTRA_NOTIFICATION_ID, notificationId)
                    }
                    val declinePendingIntent = PendingIntent.getBroadcast(
                        this,
                        baseReq + 1,
                        declineIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    )
                    builder.addAction(Notification.Action.Builder(null, "接受", acceptPendingIntent).build())
                    builder.addAction(Notification.Action.Builder(null, "拒绝", declinePendingIntent).build())
                }
            }

            "progress" -> {
                if (Build.VERSION.SDK_INT >= 36) {
                    val progressStyle = Notification.ProgressStyle().apply {
                        if (progress != null && progress in 0..100) {
                            setProgress(progress)
                            setStyledByProgress(true)
                            addProgressSegment(Notification.ProgressStyle.Segment(100).setColor(0xFF00897B.toInt()))
                        } else {
                            setProgressIndeterminate(true)
                        }
                    }
                    builder.setStyle(progressStyle)
                } else {
                    if (progress != null && progress in 0..100) {
                        builder.setProgress(100, progress, false)
                    } else {
                        builder.setProgress(0, 0, true)
                    }
                }
            }

            else -> {
                builder.setStyle(Notification.BigTextStyle().bigText(body))
            }
        }

        if (isOngoing) {
            // Request Android 16+ Live Updates / HyperOS Super Island promotion.
            // Framework Notification.Builder reads this exact extra key.
            builder.addExtras(
                android.os.Bundle().apply {
                    putBoolean("android.requestPromotedOngoing", true)
                },
            )
            if (Build.VERSION.SDK_INT >= 36 && !shortText.isNullOrBlank()) {
                builder.setShortCriticalText(shortText)
            }
        }

        notificationManager.notify(notificationId, builder.build())
        result.success(true)
    }

    private fun handleCancelTransferLiveNotification(call: MethodCall, result: MethodChannel.Result) {
        val notificationId = call.argument<Int>("notificationId")
        if (notificationId != null) {
            val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notificationManager.cancel(notificationId)
        }
        result.success(true)
    }

    private fun updateQuickPushNotification(enabled: Boolean): Boolean {
        val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (!enabled) {
            notificationManager.cancel(QUICK_PUSH_NOTIFICATION_ID)
            return true
        }
        if (!hasNotificationPermission()) {
            return false
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                QUICK_PUSH_NOTIFICATION_CHANNEL_ID,
                "剪贴板快捷推送",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                setShowBadge(false)
                enableVibration(false)
                setSound(null, null)
            }
            notificationManager.createNotificationChannel(channel)
        }

        val captureIntent = Intent(this, ClipboardCaptureActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
        }
        val capturePendingIntent = PendingIntent.getActivity(
            this,
            QUICK_PUSH_NOTIFICATION_ID,
            captureIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, QUICK_PUSH_NOTIFICATION_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val pushAction = Notification.Action.Builder(
            null,
            "立即推送",
            capturePendingIntent,
        ).build()

        val notification = builder
            .setSmallIcon(R.mipmap.ic_launcher_quicktile_foreground)
            .setColor(0xFF00897B.toInt())
            .setContentTitle("Rmsend 剪贴板快捷推送")
            .setContentText("点此立即推送剪贴板到电脑（无需切回应用）")
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(capturePendingIntent)
            .addAction(pushAction)
            .build()

        notificationManager.notify(QUICK_PUSH_NOTIFICATION_ID, notification)
        return true
    }

    /// Absolute path of the shared "Download" directory (usually /storage/emulated/0/Download).
    @Suppress("DEPRECATION")
    private fun getDownloadsDirectory(): String {
        return Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS).absolutePath
    }

    private fun isAnimationsEnabled() : Boolean {
        return Settings.Global.getFloat(this.getContentResolver(),
            Settings.Global.ANIMATOR_DURATION_SCALE, 1.0f) != 0.0f;
    }

    private fun handleScanFile(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        if (path.isNullOrBlank() || !File(path).isAbsolute) {
            result.error("INVALID_ARGUMENT", "Expected an absolute filesystem path", null)
            return
        }

        try {
            MediaScannerConnection.scanFile(applicationContext, arrayOf(path), null) { _, uri ->
                result.success(uri != null)
            }
        } catch (e: Exception) {
            result.error("SCAN_FAILED", e.message ?: "Failed to scan file", null)
        }
    }

    private fun handleGetFileDescriptor(call: MethodCall, result: MethodChannel.Result) {
        val uriString = call.argument<String>("uri")
        if (uriString == null) {
            result.error("INVALID_ARGUMENT", "Missing content URI", null)
            return
        }

        val uri = Uri.parse(uriString)
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
            result.error("INVALID_ARGUMENT", "Expected a content:// URI", null)
            return
        }

        try {
            val parcelFileDescriptor = contentResolver.openFileDescriptor(uri, "r")
            if (parcelFileDescriptor == null) {
                result.error("OPEN_FAILED", "The content provider did not return a file descriptor", null)
                return
            }

            // Ownership of the detached descriptor is transferred to the caller. It must be
            // closed by Rust (or whichever native consumer receives it) after use.
            parcelFileDescriptor.use {
                result.success(it.detachFd())
            }
        } catch (e: SecurityException) {
            result.error("PERMISSION_DENIED", e.message ?: "Permission denied for content URI", null)
        } catch (e: Exception) {
            result.error("OPEN_FAILED", e.message ?: "Failed to open content URI", null)
        }
    }

    /// Creates a new file inside a SAF directory and opens it for writing.
    ///
    /// Returns the URI of the created document (Android may rename the file on
    /// collisions) and an owned writable file descriptor. The descriptor must be
    /// closed by the native consumer it is passed to.
    private fun handleCreateFile(call: MethodCall, result: MethodChannel.Result) {
        val parentUriString = call.argument<String>("parentUri")
        val fileName = call.argument<String>("fileName")
        if (parentUriString == null || fileName == null) {
            result.error("INVALID_ARGUMENT", "Missing parentUri or fileName", null)
            return
        }

        try {
            val parentUri = Uri.parse(parentUriString)

            // A pure tree URI (content://…/tree/X) must be converted to its
            // document form before it can be used as a parent document.
            val segments = parentUri.pathSegments
            val parentDocumentUri = if (segments.size == 2 && segments[0] == "tree") {
                DocumentsContract.buildDocumentUriUsingTree(
                    parentUri,
                    DocumentsContract.getTreeDocumentId(parentUri)
                )
            } else {
                parentUri
            }

            // Providers append an extension when the MIME type does not match the one Android maps the
            // file's extension to (e.g. "test.conf" as text/plain becomes "test.conf.txt"), so derive it
            // from the same map. application/octet-stream keeps the name as-is for unknown extensions.
            val extension = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
            val mimeType = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
                ?: "application/octet-stream"

            val documentUri =
                DocumentsContract.createDocument(contentResolver, parentDocumentUri, mimeType, fileName)
            if (documentUri == null) {
                result.error("CREATE_FAILED", "Could not create $fileName in $parentUriString", null)
                return
            }

            // "wt" is write + truncate: the document is new, unless the provider
            // handed out an existing one instead of creating a second document.
            val parcelFileDescriptor = contentResolver.openFileDescriptor(documentUri, "wt")
            if (parcelFileDescriptor == null) {
                result.error("OPEN_FAILED", "The content provider did not return a file descriptor", null)
                return
            }

            parcelFileDescriptor.use {
                result.success(
                    mapOf(
                        "uri" to documentUri.toString(),
                        "fd" to it.detachFd(),
                        "displayName" to queryDocumentDisplayName(documentUri, fileName),
                    )
                )
            }
        } catch (e: SecurityException) {
            result.error("PERMISSION_DENIED", e.message ?: "Permission denied for content URI", null)
        } catch (e: Exception) {
            result.error("CREATE_FAILED", e.message ?: "Failed to create file", null)
        }
    }

    /// Returns the name the provider actually assigned. Providers append a
    /// number on name collisions, so this can differ from the requested name.
    private fun queryDocumentDisplayName(uri: Uri, fallback: String): String {
        return try {
            contentResolver.query(
                uri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) ?: fallback else fallback
            } ?: fallback
        } catch (e: Exception) {
            fallback
        }
    }

    /// Deletes a document this app created, used to clean up a partial receive.
    private fun handleDeleteContentUri(call: MethodCall, result: MethodChannel.Result) {
        val uriString = call.argument<String>("uri")
        if (uriString == null) {
            result.error("INVALID_ARGUMENT", "Missing content URI", null)
            return
        }

        val uri = Uri.parse(uriString)
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
            result.error("INVALID_ARGUMENT", "Expected a content:// URI", null)
            return
        }

        try {
            result.success(DocumentsContract.deleteDocument(contentResolver, uri))
        } catch (e: java.io.FileNotFoundException) {
            // Already gone: cleanup is idempotent.
            result.success(false)
        } catch (e: SecurityException) {
            result.error("PERMISSION_DENIED", e.message ?: "Permission denied for content URI", null)
        } catch (e: Exception) {
            result.error("DELETE_FAILED", e.message ?: "Failed to delete content URI", null)
        }
    }

    /// Opens an existing document created by [handleCreateFile] for writing,
    /// discarding its current content.
    ///
    /// Used to write a file again after a failed attempt, so that it keeps its
    /// name instead of being created a second time under a numbered one.
    ///
    /// Returns an owned writable file descriptor. It stays open after this call
    /// and must be closed by the native consumer it is passed to.
    private fun handleOpenFileForWriting(call: MethodCall, result: MethodChannel.Result) {
        val uriString = call.argument<String>("uri")
        if (uriString == null) {
            result.error("INVALID_ARGUMENT", "Missing content URI", null)
            return
        }

        val uri = Uri.parse(uriString)
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
            result.error("INVALID_ARGUMENT", "Expected a content:// URI", null)
            return
        }

        try {
            // "wt" is write + truncate. A document provider may ignore the
            // truncation, so the writer additionally shortens the file itself.
            val parcelFileDescriptor = contentResolver.openFileDescriptor(uri, "wt")
            if (parcelFileDescriptor == null) {
                result.error("OPEN_FAILED", "The content provider did not return a file descriptor", null)
                return
            }

            parcelFileDescriptor.use {
                result.success(it.detachFd())
            }
        } catch (e: SecurityException) {
            result.error("PERMISSION_DENIED", e.message ?: "Permission denied for content URI", null)
        } catch (e: Exception) {
            result.error("OPEN_FAILED", e.message ?: "Failed to open content URI", null)
        }
    }

    private fun openDirectoryPicker(onlyPath: Boolean) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        startActivityForResult(
            intent,
            if (onlyPath) REQUEST_CODE_PICK_DIRECTORY_PATH else REQUEST_CODE_PICK_DIRECTORY
        )
    }

    private fun openFilePicker() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            putExtra("multi-pick", true)
            type = "*/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        startActivityForResult(intent, REQUEST_CODE_PICK_FILE)
    }

    @SuppressLint("WrongConstant")
    @Override
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (resultCode == Activity.RESULT_CANCELED) {
            pendingResult?.error("CANCELED", "Canceled", null)
            pendingResult = null
            return
        }

        if (resultCode != Activity.RESULT_OK || data == null) {
            pendingResult?.error("Error $resultCode", "Failed to access directory or file", null)
            pendingResult = null
            return
        }

        when (requestCode) {
            REQUEST_CODE_SCAN_QR -> {
                val qrText = data.getStringExtra(QrScannerActivity.EXTRA_QR_RESULT)
                pendingResult?.success(qrText)
                pendingResult = null
            }

            REQUEST_CODE_PICK_DIRECTORY -> {
                val uri: Uri? = data.data
                val takeFlags: Int =
                    data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                if (uri != null) {
                    contentResolver.takePersistableUriPermission(uri, takeFlags)

                    val files = mutableListOf<FileInfo>()
                    listFiles(uri, files)
                    val resultData = PickDirectoryResult(uri.toString(), files)
                    pendingResult?.success(resultData.toMap())
                    pendingResult = null
                } else {
                    pendingResult?.error("Error", "Failed to access directory", null)
                    pendingResult = null
                }
            }

            REQUEST_CODE_PICK_DIRECTORY_PATH -> {
                val uri: Uri? = data.data
                val takeFlags: Int =
                    data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                if (uri != null) {
                    contentResolver.takePersistableUriPermission(uri, takeFlags)
                    pendingResult?.success(uri.toString())
                    pendingResult = null
                } else {
                    pendingResult?.error("Error", "Failed to access directory", null)
                    pendingResult = null
                }
            }

            REQUEST_CODE_PICK_FILE -> {
                val uriList: List<Uri> = when {
                    data.clipData != null -> {
                        val clipData = data.clipData
                        val uris = mutableListOf<Uri>()
                        for (i in 0 until clipData!!.itemCount) {
                            uris.add(clipData.getItemAt(i).uri)
                        }
                        uris
                    }

                    data.data != null -> listOf(data.data!!)
                    else -> {
                        pendingResult?.error("Error", "Failed to access file", null)
                        return
                    }
                }

                val takeFlags: Int =
                    data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)

                val resultList = mutableListOf<FileInfo>()
                for (uri in uriList) {
                    contentResolver.takePersistableUriPermission(uri, takeFlags)
                    val documentFile = FastDocumentFile.fromDocumentUri(this, uri)
                    if (documentFile == null) {
                        pendingResult?.error("Error", "Failed to access file", null)
                        return
                    }
                    resultList.add(
                        FileInfo(
                            name = documentFile.name,
                            size = documentFile.size,
                            uri = uri.toString(),
                            lastModified = documentFile.lastModified?.toRfc3339(),
                        )
                    )
                }

                pendingResult?.success(resultList.map { it.toMap() })
                pendingResult = null
            }
        }
    }

    private fun listFiles(uri: Uri, files: MutableList<FileInfo>) {
        val pickedDir: FastDocumentFile = FastDocumentFile.fromTreeUri(this, uri)

        for (file in pickedDir.listFiles()) {
            if (file.isDirectory) {
                // Recursive call
                listFiles(file.uri, files)
            } else if (file.isFile) {
                files.add(
                    FileInfo(
                        name = file.name,
                        size = file.size,
                        uri = file.uri.toString(),
                        lastModified = file.lastModified?.toRfc3339(),
                    ),
                )
            }
        }
    }

    @SuppressLint("WrongConstant")
    private fun handleCreateDirectory(call: MethodCall, result: MethodChannel.Result) {
        val documentUri = Uri.parse(call.argument<String>("documentUri")!!)
        val directoryName = call.argument<String>("directoryName")!!

        if (folderExists(documentUri, directoryName)) {
            result.success(null)
            return
        }

        DocumentsContract.createDocument(
            context.contentResolver, documentUri, DocumentsContract.Document.MIME_TYPE_DIR,
            directoryName
        )

        result.success(null)
    }

    private fun folderExists(documentUri: Uri, folderName: String): Boolean {
        var cursor: Cursor? = null
        try {
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(documentUri, DocumentsContract.getDocumentId(documentUri))
            cursor = contentResolver.query(
                childrenUri,
                arrayOf(
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                    DocumentsContract.Document.COLUMN_MIME_TYPE
                ),
                null,
                null,
                null,
            )

            if (cursor != null) {
                while (cursor.moveToNext()) {
                    val displayName = cursor.getString(0)
                    val mimeType = cursor.getString(1)

                    if (folderName == displayName && DocumentsContract.Document.MIME_TYPE_DIR == mimeType) {
                        return true
                    }
                }
            }
        } finally {
            cursor?.close()
        }
        return false
    }

    private fun openGallery() {
        val intent = Intent()
        intent.action = Intent.ACTION_VIEW
        intent.type = "image/*"
        startActivity(intent)
    }
}

data class PickDirectoryResult(
    val directoryUri: String,
    val files: List<FileInfo>,
) {
    fun toMap(): Map<String, Any> {
        return mapOf(
            "directoryUri" to directoryUri,
            "files" to files.map { it.toMap() }
        )
    }
}

data class FileInfo(
    val name: String,
    val size: Long,
    val uri: String,
    val lastModified: String?
) {
    fun toMap(): Map<String, Any?> {
        return mapOf(
            "name" to name,
            "size" to size,
            "uri" to uri,
            "lastModified" to lastModified
        )
    }
}

/// Formats milliseconds since epoch as an RFC 3339 string in UTC.
private fun Long.toRfc3339(): String {
    val format = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
    format.timeZone = TimeZone.getTimeZone("UTC")
    return format.format(Date(this))
}
