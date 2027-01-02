package io.github.notoboto.mnemos

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.result.contract.ActivityResultContracts
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * «io.github.notoboto.mnemos/always_online» (requirements 3.7): `start` and
 * `stop` of [AlwaysOnlineService], and `askNotifications`, the permission
 * for its notification (Android 13+). Made with the activity (the answer is
 * registered before the activity starts).
 */
class AlwaysOnlineChannel(private val activity: FragmentActivity) :
    MethodChannel.MethodCallHandler {
    private var asked: MethodChannel.Result? = null

    private val permission = activity.registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
        asked?.success(granted)
        asked = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                AlwaysOnlineService.start(
                    activity,
                    call.argument<String>("title")!!,
                    call.argument<String>("text")!!,
                )
                result.success(null)
            }
            "stop" -> {
                AlwaysOnlineService.stop(activity)
                result.success(null)
            }
            "askNotifications" -> askNotifications(result)
            else -> result.notImplemented()
        }
    }

    private fun askNotifications(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33 ||
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
        } else if (asked != null) {
            result.success(false) // already on screen
        } else {
            asked = result
            permission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    companion object {
        const val CHANNEL = "io.github.notoboto.mnemos/always_online"
    }
}
