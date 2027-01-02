package io.github.notoboto.mnemos

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log

/**
 * «Всегда на связи» (requirements 3.7; docs/ARCHITECTURE.md, section 10): does
 * no work itself, it keeps the process of the app alive while Dart holds
 * the connection to Telegram. No timers, no wakelocks (INVARIANTS.md #32).
 *
 * Never outlives Dart: not sticky, and [MainActivity] stops it with the
 * Flutter engine. Otherwise the notification would promise a connection
 * nobody keeps.
 */
class AlwaysOnlineService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val title = intent?.getStringExtra(TITLE)
        val text = intent?.getStringExtra(TEXT)
        if (title == null || text == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            show(title, text)
            shown = title to text
        } catch (e: IllegalStateException) {
            // ForegroundServiceStartNotAllowedException (Android 12+): the
            // app left the screen meanwhile. Dart asks again on return.
            Log.w("mnemos", "always online: ${e.javaClass.simpleName}")
            stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun show(title: String, text: String) {
        // The name follows the app's language.
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, title, NotificationManager.IMPORTANCE_LOW)
                .apply { setShowBadge(false) },
        )
        val open = packageManager.getLaunchIntentForPackage(packageName)?.let {
            PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE)
        }
        val builder = Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(open)
            .setShowWhen(false)
            .setOngoing(true)
        if (Build.VERSION.SDK_INT >= 31) {
            // At once: the user has just turned it on.
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(ID, builder.build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(ID, builder.build())
        }
    }

    override fun onDestroy() {
        shown = null
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL = "always_online"
        private const val ID = 1
        private const val TITLE = "title"
        private const val TEXT = "text"

        /** The texts of the running service, null: it does not run. */
        private var shown: Pair<String, String>? = null

        val running get() = shown != null

        /**
         * A plain start, not startForegroundService: that one crashes the
         * app when it is stopped before the service came to
         * startForeground. Allowed while the app is on screen.
         */
        fun start(context: Context, title: String, text: String) {
            if (shown == title to text) return
            try {
                context.startService(
                    Intent(context, AlwaysOnlineService::class.java)
                        .putExtra(TITLE, title)
                        .putExtra(TEXT, text),
                )
            } catch (e: IllegalStateException) {
                // BackgroundServiceStartNotAllowedException: as above.
                Log.w("mnemos", "always online: ${e.javaClass.simpleName}")
            }
        }

        fun stop(context: Context) {
            // Now, not in onDestroy: a start right after this (a profile
            // switch) must not find it running.
            shown = null
            context.stopService(Intent(context, AlwaysOnlineService::class.java))
        }
    }
}
