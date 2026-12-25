package tw.com.tutorarthur.camboard.client

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val BACKGROUND_CHANNEL = "tw.com.tutorarthur.camboard.client/background"
    }

    private var alerts: BoardAlerts? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 紀錄檔放在外部儲存空間裡 App 自己的資料夾（見 debug_log.dart）。
        // 這個資料夾要向系統要一次才會建立；Dart 那邊在它存在時才用它。
        try {
            getExternalFilesDir(null)
        } catch (_: Throwable) {
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CameraControl.CHANNEL)
            .setMethodCallHandler(CameraControl(this))
        alerts?.dispose()
        alerts = BoardAlerts(
            applicationContext,
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BoardAlerts.CHANNEL),
        )
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BACKGROUND_CHANNEL)
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "start" -> {
                            askForNotifications()
                            BoardService.start(this)
                            result.success(null)
                        }
                        "stop" -> {
                            BoardService.stop(this)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Throwable) {
                    result.error("background", e.message ?: e.toString(), null)
                }
            }
    }

    /**
     * Android 13 起，通知要使用者同意才看得到。不等結果：不同意時前景服務照樣有效，
     * 只是通知列上看不到那一則通知。
     */
    private fun askForNotifications() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val permission = Manifest.permission.POST_NOTIFICATIONS
        if (checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) return
        requestPermissions(arrayOf(permission), 0)
    }

    /** 畫面真的結束（不是轉螢幕）時，Flutter 那邊也跟著沒了，前景服務不能留著。 */
    override fun onDestroy() {
        if (isFinishing) BoardService.stop(this)
        alerts?.dispose()
        alerts = null
        super.onDestroy()
    }
}
