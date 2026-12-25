package tw.com.tutorarthur.camboard.client

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * App 不在畫面上時用的、會響的通知：有人開始看了、已經自動撤銷註冊。
 *
 * 什麼時候發由 Flutter 那邊決定（`board_alerts.dart`），這裡只負責顯示。跟「註冊中」
 * 那一則（[BoardService]）用不同的頻道：那一則一直留著、不出聲。
 */
class BoardAlerts(private val context: Context, private val channel: MethodChannel) :
    MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "tw.com.tutorarthur.camboard.client/alerts"

        /** 使用者在通知上按了「不給看了」。由 [BoardService] 收下。 */
        const val ACTION_STOP_SHOWING = "tw.com.tutorarthur.camboard.client.STOP_SHOWING"

        private const val CHANNEL_ID = "alerts"
        private const val VIEWER_ID = 2
        private const val UNREGISTERED_ID = 3

        /** 目前這個畫面的那一個。畫面結束後是 null。 */
        private var current: BoardAlerts? = null

        fun stopShowing() {
            current?.channel?.invokeMethod("stopShowing", null)
        }

        /** 「有人正在看」的通知收掉：沒有人在看了，或背後的程式已經不在。 */
        fun clearViewers(context: Context) {
            manager(context).cancel(VIEWER_ID)
        }

        private fun manager(context: Context) =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    }

    init {
        current = this
        channel.setMethodCallHandler(this)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        if (current === this) current = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "viewerJoined" -> show(
                    VIEWER_ID,
                    call.argument<String>("text")!!,
                    call.argument<String>("action"),
                )
                "clearViewers" -> clearViewers(context)
                "autoUnregistered" -> show(UNREGISTERED_ID, call.argument<String>("text")!!, null)
                else -> {
                    result.notImplemented()
                    return
                }
            }
            result.success(null)
        } catch (e: Throwable) {
            result.error("alerts", e.message ?: e.toString(), null)
        }
    }

    private fun show(id: Int, text: String, stopLabel: String?) {
        val manager = manager(context)
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                // 高重要性：會響，而且會跳出來。
                NotificationChannel(CHANNEL_ID, "提醒", NotificationManager.IMPORTANCE_HIGH),
            )
            Notification.Builder(context, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
                .setPriority(Notification.PRIORITY_HIGH)
                .setDefaults(Notification.DEFAULT_ALL)
        }
        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        builder
            .setSmallIcon(R.drawable.ic_stat_board)
            .setContentTitle("鄉民看板")
            .setContentText(text)
            .setContentIntent(open)
            .setAutoCancel(true)
        if (stopLabel != null) {
            val stop = PendingIntent.getService(
                context,
                0,
                Intent(context, BoardService::class.java).setAction(ACTION_STOP_SHOWING),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            builder.addAction(Notification.Action.Builder(null, stopLabel, stop).build())
        }
        manager.notify(id, builder.build())
    }
}
