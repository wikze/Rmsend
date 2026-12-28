package org.localsend.localsend_app

import android.content.ClipData
import android.content.Context
import android.content.pm.PackageManager
import android.os.IBinder
import android.util.Log
import rikka.shizuku.Shizuku
import rikka.shizuku.ShizukuBinderWrapper
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

/**
 * Optional Shizuku-backed background clipboard monitor for Android 10+ / HyperOS.
 *
 * Uses the user-authorized Shizuku shell binder to query Android's `IClipboard`
 * system service without requiring root or forcing accessibility/IME hacks.
 * No timer runs unless explicitly enabled by the user.
 */
object ShizukuClipboardMonitor {
    private const val TAG = "ShizukuClipboard"
    private const val SHIZUKU_PACKAGE = "moe.shizuku.privileged.api"
    private const val POLL_INTERVAL_MS = 1200L

    @Volatile
    private var executor: ScheduledExecutorService? = null

    @Volatile
    private var lastSeenText: String? = null

    @Volatile
    private var knownLocalText: String? = null

    @Volatile
    private var seeded = false

    fun getStatus(context: Context): String {
        return try {
            if (Shizuku.pingBinder()) {
                if (Shizuku.isPreV11()) {
                    "not_running"
                } else if (Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED) {
                    "ready"
                } else {
                    "permission_denied"
                }
            } else {
                if (isPackageInstalled(context, SHIZUKU_PACKAGE)) "not_running" else "not_installed"
            }
        } catch (_: Throwable) {
            if (isPackageInstalled(context, SHIZUKU_PACKAGE)) "not_running" else "not_installed"
        }
    }

    private fun isPackageInstalled(context: Context, packageName: String): Boolean {
        return try {
            context.packageManager.getPackageInfo(packageName, 0)
            true
        } catch (_: PackageManager.NameNotFoundException) {
            false
        } catch (_: Throwable) {
            false
        }
    }

    fun requestPermission(requestCode: Int, onResult: (Boolean) -> Unit) {
        try {
            if (!Shizuku.pingBinder() || Shizuku.isPreV11()) {
                onResult(false)
                return
            }
            if (Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED) {
                onResult(true)
                return
            }
            val listener = object : Shizuku.OnRequestPermissionResultListener {
                override fun onRequestPermissionResult(code: Int, grantResult: Int) {
                    if (code != requestCode) return
                    Shizuku.removeRequestPermissionResultListener(this)
                    onResult(grantResult == PackageManager.PERMISSION_GRANTED)
                }
            }
            Shizuku.addRequestPermissionResultListener(listener)
            Shizuku.requestPermission(requestCode)
        } catch (e: Throwable) {
            Log.w(TAG, "Failed to request Shizuku permission", e)
            onResult(false)
        }
    }

    fun markKnownText(text: String) {
        knownLocalText = text
        lastSeenText = text
    }

    fun isRunning(): Boolean = executor != null

    @Synchronized
    fun start(context: Context, onChanged: (String) -> Unit): Boolean {
        if (getStatus(context) != "ready") {
            return false
        }
        if (executor != null) {
            return true
        }
        seeded = false
        val appContext = context.applicationContext
        val exec = Executors.newSingleThreadScheduledExecutor { r ->
            Thread(r, "rmsend-shizuku-clipboard").apply { isDaemon = true }
        }
        executor = exec
        exec.scheduleWithFixedDelay(
            {
                try {
                    if (!Shizuku.pingBinder() || Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED) {
                        stop()
                        return@scheduleWithFixedDelay
                    }
                    val text = readClipboardViaShizuku(appContext)
                    if (!seeded) {
                        seeded = true
                        if (!text.isNullOrEmpty()) {
                            lastSeenText = text
                        }
                        return@scheduleWithFixedDelay
                    }
                    if (!text.isNullOrBlank() && text != lastSeenText && text != knownLocalText) {
                        lastSeenText = text
                        onChanged(text)
                    }
                } catch (e: Throwable) {
                    Log.w(TAG, "Shizuku clipboard poll failed", e)
                }
            },
            0L,
            POLL_INTERVAL_MS,
            TimeUnit.MILLISECONDS,
        )
        return true
    }

    @Synchronized
    fun stop() {
        executor?.shutdownNow()
        executor = null
        seeded = false
    }

    private fun readClipboardViaShizuku(context: Context): String? {
        val serviceManager = Class.forName("android.os.ServiceManager")
        val getService = serviceManager.getMethod("getService", String::class.java)
        val rawBinder = getService.invoke(null, "clipboard") as? IBinder ?: return null
        val wrapped = ShizukuBinderWrapper(rawBinder)
        val stub = Class.forName("android.content.IClipboard\$Stub")
        val asInterface = stub.getMethod("asInterface", IBinder::class.java)
        val clipboardService = asInterface.invoke(null, wrapped) ?: return null

        val methods = clipboardService.javaClass.methods
            .filter { it.name == "getPrimaryClip" }
            .sortedByDescending { it.parameterTypes.size }

        for (method in methods) {
            val paramTypes = method.parameterTypes
            val args = arrayOfNulls<Any?>(paramTypes.size)
            var stringIndex = 0
            var supported = true
            for (i in paramTypes.indices) {
                when (paramTypes[i]) {
                    String::class.java -> {
                        args[i] = if (stringIndex == 0) "com.android.shell" else null
                        stringIndex++
                    }
                    Int::class.javaPrimitiveType, Int::class.javaObjectType -> args[i] = 0
                    Boolean::class.javaPrimitiveType, Boolean::class.javaObjectType -> args[i] = false
                    else -> {
                        supported = false
                        break
                    }
                }
            }
            if (!supported) continue

            try {
                val clip = method.invoke(clipboardService, *args) as? ClipData ?: continue
                if (clip.itemCount > 0) {
                    val item = clip.getItemAt(0)
                    return item.text?.toString() ?: item.coerceToText(context)?.toString()
                }
                return null
            } catch (_: Throwable) {
                // Try the next overloaded signature for this Android version.
            }
        }
        return null
    }
}
