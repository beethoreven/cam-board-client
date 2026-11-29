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

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CameraControl.CHANNEL)
            .setMethodCallHandler(CameraControl(this))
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
        super.onDestroy()
    }
}
