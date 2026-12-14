package io.github.notoboto.mnemos.lab

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Check 19 (plan/STAGE_01.md): a foreground service of type specialUse, as
 * planned for "Always online" (requirements 3.7). It does no work: it only
 * shows whether Android keeps it running longer than 6 hours and whether
 * onTimeout is ever called. No timers, no wakelocks (INVARIANTS.md #32).
 * Start, stop and timeout times are kept in SharedPreferences.
 */
class LabKeepAliveService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL, "Mnemos Lab", NotificationManager.IMPORTANCE_LOW),
        )
        val notification = Notification.Builder(this, CHANNEL)
            .setContentTitle("Mnemos Lab: always online test")
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(1, notification)
        }
        prefs(this).edit()
            .putLong("started_at", System.currentTimeMillis())
            .putLong("stopped_at", 0)
            .putInt("starts", prefs(this).getInt("starts", 0) + 1)
            .apply()
        return START_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        prefs(this).edit()
            .putInt("timeouts", prefs(this).getInt("timeouts", 0) + 1)
            .putLong("last_timeout_at", System.currentTimeMillis())
            .apply()
        stopSelf()
    }

    override fun onDestroy() {
        prefs(this).edit().putLong("stopped_at", System.currentTimeMillis()).apply()
        super.onDestroy()
    }

    companion object {
        private const val CHANNEL = "mnemos_lab"

        private fun prefs(context: Context) =
            context.getSharedPreferences("mnemos_lab_keepalive", Context.MODE_PRIVATE)

        fun status(context: Context): Map<String, Any?> {
            val p = prefs(context)
            val started = p.getLong("started_at", 0)
            val stopped = p.getLong("stopped_at", 0)
            val end = if (stopped > started) stopped else System.currentTimeMillis()
            return mapOf(
                "starts" to p.getInt("starts", 0),
                "running_or_last_hours" to if (started == 0L) 0.0 else (end - started) / 3_600_000.0,
                "stopped" to (stopped > started),
                "timeouts" to p.getInt("timeouts", 0),
            )
        }
    }
}
