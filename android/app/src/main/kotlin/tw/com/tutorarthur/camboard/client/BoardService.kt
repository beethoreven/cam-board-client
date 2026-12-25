package tw.com.tutorarthur.camboard.client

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
import android.util.Log

/**
 * 註冊期間一直開著的前景服務。
 *
 * 它自己不做事：伺服器、鏡頭、視訊都還是 Flutter 那邊在跑。它的用途是讓系統知道
 * 「這個程式正在用鏡頭給別人看」，退到背景或螢幕關掉時才不會被停掉、鏡頭才不會被
 * 收走。另外拿著兩把鎖：螢幕關掉後處理器不休眠、Wi-Fi 不降速。
 *
 * 類型是 camera：Android 14 起，背景中要用鏡頭只能靠這一種前景服務，而且要在
 * 程式還在前景時啟動（註冊是使用者在畫面上按的，所以符合）。
 */
class BoardService : Service() {
    companion object {
        private const val TAG = "CamBoardService"
        private const val CHANNEL_ID = "registered"
        private const val NOTIFICATION_ID = 1

        fun start(context: Context) {
            val intent = Intent(context, BoardService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, BoardService::class.java))
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == BoardAlerts.ACTION_STOP_SHOWING) {
            // 通知上的「不給看了」。真正結束觀看的是 Flutter 那邊。
            BoardAlerts.stopShowing()
            BoardAlerts.clearViewers(this)
            // 已經撤銷註冊了才按到留下來的通知：服務本來沒在跑，不要為了它留著。
            if (wakeLock == null) stopSelf()
            return START_NOT_STICKY
        }
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        holdLocks()
        Log.i(TAG, "前景服務開始")
        // 程式被系統停掉之後不要自己重開：那時 Flutter 那邊已經不在，
        // 重開只會留下一則背後沒有東西的通知。
        return START_NOT_STICKY
    }

    /** 使用者把 App 從最近使用滑掉：畫面和伺服器都沒了，通知也要跟著消失。 */
    override fun onTaskRemoved(rootIntent: Intent?) {
        Log.i(TAG, "App 被滑掉，結束前景服務")
        stopSelf()
    }

    override fun onDestroy() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wifiLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        wifiLock = null
        BoardAlerts.clearViewers(this)
        Log.i(TAG, "前景服務結束")
        super.onDestroy()
    }

    private fun holdLocks() {
        if (wakeLock == null) {
            val power = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "cam-board:registered")
                .apply { setReferenceCounted(false); acquire() }
        }
        if (wifiLock == null) {
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wifi.createWifiLock(mode, "cam-board:registered")
                .apply { setReferenceCounted(false); acquire() }
        }
    }

    private fun buildNotification(): Notification {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                // 低重要性：不發出聲音、不跳出來，只留在通知列上。
                NotificationChannel(CHANNEL_ID, "註冊中", NotificationManager.IMPORTANCE_LOW),
            )
        }
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setSmallIcon(R.drawable.ic_stat_board)
            .setContentTitle("鄉民看板")
            .setContentText("註冊中，同一個網路上的鄉民端可以看到畫面")
            .setContentIntent(open)
            .setOngoing(true)
            .build()
    }
}
