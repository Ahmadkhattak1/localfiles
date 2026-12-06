package app.localfiles

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import app.localfiles.ui.MainActivity

/**
 * A foreground service that keeps LocalFiles running while this phone shares files or transfers run.
 * It holds a Wi-Fi lock so transfers stay fast with the screen off.
 */
class LocalFilesService : Service() {
    private var wifiLock: WifiManager.WifiLock? = null
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        channel(this)
        @Suppress("DEPRECATION")
        wifiLock = getSystemService(WifiManager::class.java)
            ?.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "localfiles:wifi")?.apply { setReferenceCounted(false); acquire() }
        wakeLock = getSystemService(PowerManager::class.java)
            ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "localfiles:transfers")?.apply { setReferenceCounted(false) }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val n = notification(this)
        if (Build.VERSION.SDK_INT >= 34) startForeground(ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        else startForeground(ID, n)
        // Keep the CPU awake only while files are moving.
        val st = LocalFilesApp.state
        if (st.transfers.active > 0 || st.sync.running) wakeLock?.acquire(60 * 60 * 1000L) else wakeLock?.takeIf { it.isHeld }?.release()
        if (st.server == null && st.transfers.active == 0 && !st.sync.running) stopSelf()
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        wifiLock?.takeIf { it.isHeld }?.release()
        wakeLock?.takeIf { it.isHeld }?.release()
        super.onDestroy()
    }

    companion object {
        private const val ID = 1
        private const val CHANNEL = "status"
        @Volatile private var running = false

        private fun channel(ctx: Context) {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            if (nm.getNotificationChannel(CHANNEL) == null) {
                nm.createNotificationChannel(NotificationChannel(CHANNEL, "Sharing and transfers", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "Shown while LocalFiles shares this phone or moves files"
                    setShowBadge(false)
                })
            }
        }

        fun notification(ctx: Context): Notification {
            val st = LocalFilesApp.state
            val parts = mutableListOf<String>()
            st.server?.let { parts += "Sharing on port ${it.port} · PIN ${st.settings.pin}" }
            val active = st.transfers.active
            if (active > 0) parts += "$active transfer${if (active == 1) "" else "s"} running"
            if (st.sync.running) parts += "Syncing folders"
            val title = when {
                st.server != null -> "Sharing ${st.settings.deviceName}"
                active > 0 -> "Moving files"
                else -> "LocalFiles"
            }
            val open = PendingIntent.getActivity(ctx, 0, Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            return Notification.Builder(ctx, CHANNEL)
                .setSmallIcon(android.R.drawable.stat_sys_upload)
                .setContentTitle(title)
                .setContentText(parts.joinToString(" · ").ifEmpty { "Ready" })
                .setContentIntent(open)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .build()
        }

        /** Updates the notification text. */
        fun refresh(ctx: Context) {
            channel(ctx)
            val st = LocalFilesApp.state
            if (st.server == null && st.transfers.active == 0 && !st.sync.running) return
            runCatching { ctx.getSystemService(NotificationManager::class.java).notify(ID, notification(ctx)) }
        }
    }
}
