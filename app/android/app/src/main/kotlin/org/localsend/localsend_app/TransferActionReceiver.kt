package org.localsend.localsend_app

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class TransferActionReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_ACCEPT_TRANSFER = "org.localsend.localsend_app.ACTION_ACCEPT_TRANSFER"
        const val ACTION_DECLINE_TRANSFER = "org.localsend.localsend_app.ACTION_DECLINE_TRANSFER"
        const val EXTRA_SESSION_ID = "sessionId"
        const val EXTRA_NOTIFICATION_ID = "notificationId"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = when (intent.action) {
            ACTION_ACCEPT_TRANSFER -> "accept"
            ACTION_DECLINE_TRANSFER -> "decline"
            else -> return
        }
        val sessionId = intent.getStringExtra(EXTRA_SESSION_ID) ?: return
        val notificationId = intent.getIntExtra(EXTRA_NOTIFICATION_ID, -1)

        if (action == "decline" && notificationId >= 0) {
            val notificationManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notificationManager.cancel(notificationId)
        }

        MainActivity.deliverIncomingTransferAction(context, sessionId, action, notificationId)
    }
}
