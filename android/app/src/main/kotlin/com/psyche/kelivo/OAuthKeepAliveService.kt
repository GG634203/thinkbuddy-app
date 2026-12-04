package com.psyche.kelivo

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat

/**
 * Keeps the process (and Dart's loopback OAuth listener) alive while the
 * browser is in front. This is a started foreground service only: nothing binds
 * to it, unlike [OAuthBrowserService], which Chrome binds through KEEP_ALIVE.
 * Keeping the two roles in one instance would leave the notification posted
 * after [android.app.Service.stopSelf] while a client is still bound.
 */
class OAuthKeepAliveService : Service() {
    companion object {
        private const val TAG = "OAuthFlow"
        private const val CHANNEL_ID = "oauth_keepalive"
        private const val NOTIFICATION_ID = 9
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = buildNotification()
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
            Log.d(TAG, "keep-alive: foreground started")
        } catch (error: RuntimeException) {
            // A refused start must not crash the app mid-authorization; the
            // browser flow continues without the keep-alive.
            Log.w(TAG, "keep-alive: startForeground failed: $error")
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        Log.d(TAG, "keep-alive: foreground service destroyed")
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    private fun buildNotification() = NotificationCompat.Builder(this, CHANNEL_ID)
        .setSmallIcon(R.drawable.ic_background_generation)
        .setContentTitle(getString(R.string.oauth_keepalive_title))
        .setOngoing(true)
        .setOnlyAlertOnce(true)
        .setSilent(true)
        .setCategory(NotificationCompat.CATEGORY_SERVICE)
        .setPriority(NotificationCompat.PRIORITY_MIN)
        .build()

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
    }

    /** Android 8+ needs the channel before the notification is posted. */
    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    getString(R.string.oauth_keepalive_channel),
                    NotificationManager.IMPORTANCE_MIN,
                ).apply {
                    setShowBadge(false)
                    setSound(null, null)
                },
            )
        }
    }
}
