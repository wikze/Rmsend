package org.localsend.localsend_app

import android.app.Activity
import android.content.ClipboardManager
import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.widget.Toast

/**
 * Invisible translucent trampoline activity that briefly acquires window focus
 * so Android 10+ grants clipboard read access when triggered from the Quick
 * Settings Tile or the optional persistent quick-push notification.
 */
class ClipboardCaptureActivity : Activity() {
    private val handler = Handler(Looper.getMainLooper())
    private var captured = false
    private val timeoutRunnable = Runnable { finishSilently() }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }

    override fun onResume() {
        super.onResume()
        // Never leave an invisible activity hanging if focus never arrives.
        handler.postDelayed(timeoutRunnable, 1500L)
    }

    override fun onPause() {
        super.onPause()
        handler.removeCallbacks(timeoutRunnable)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || captured) {
            return
        }
        captured = true
        handler.removeCallbacks(timeoutRunnable)
        window.decorView.postDelayed({
            readAndDeliverClipboard()
            finishSilently()
        }, 60L)
    }

    private fun readAndDeliverClipboard() {
        try {
            val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            val clip = clipboard.primaryClip
            val text = if (clip != null && clip.itemCount > 0) {
                clip.getItemAt(0).coerceToText(this)?.toString()
            } else {
                null
            }
            if (text.isNullOrBlank()) {
                Toast.makeText(applicationContext, "剪贴板为空", Toast.LENGTH_SHORT).show()
                return
            }
            MainActivity.deliverQuickPushClipboard(applicationContext, text)
        } catch (e: Exception) {
            Toast.makeText(applicationContext, "读取剪贴板失败", Toast.LENGTH_SHORT).show()
        }
    }

    private fun finishSilently() {
        if (!isFinishing) {
            finish()
            @Suppress("DEPRECATION")
            overridePendingTransition(0, 0)
        }
    }

    override fun onDestroy() {
        handler.removeCallbacksAndMessages(null)
        super.onDestroy()
    }
}
