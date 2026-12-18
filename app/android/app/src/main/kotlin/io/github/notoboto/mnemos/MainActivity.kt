package io.github.notoboto.mnemos

import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.PersistableBundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// A FragmentActivity: BiometricPrompt needs one.
class MainActivity : FlutterFragmentActivity() {
    private var screen: MethodChannel? = null
    private var secureSetting = false

    private fun applySecure() {
        if (secureSetting) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
    }

    /** The screen went off: the app lock may lock (requirements 8.5). */
    private val screenOff = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == Intent.ACTION_SCREEN_OFF) {
                screen?.invokeMethod("off", null)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(messenger, KeyPrinter.CHANNEL)
            .setMethodCallHandler(KeyPrinter(this))
        MethodChannel(messenger, BiometricLock.CHANNEL)
            .setMethodCallHandler(BiometricLock(this))
        screen = MethodChannel(messenger, "io.github.notoboto.mnemos/screen")
        // FLAG_SECURE by the setting «Запретить снимки экрана»: no
        // screenshots, and a blank picture in the app switcher.
        MethodChannel(messenger, "io.github.notoboto.mnemos/window")
            .setMethodCallHandler { call, result ->
                if (call.method == "setSecure") {
                    secureSetting = call.arguments == true
                    applySecure()
                    result.success(null)
                } else if (call.method == "setRecentsHidden") {
                    // While the app lock is on: no picture of the app in
                    // the app switcher (requirements 8.5). Android 13+ has
                    // a call for it; on older ones the Dart side draws a
                    // cover before the app leaves the screen.
                    if (Build.VERSION.SDK_INT >= 33) {
                        setRecentsScreenshotEnabled(call.arguments != true)
                    }
                    result.success(null)
                } else if (call.method == "copySecret") {
                    // The recovery key (requirements 8.4): marked sensitive
                    // on Android 13+, so the system shows no preview of it.
                    val clip = ClipData.newPlainText("", call.arguments as String)
                    if (Build.VERSION.SDK_INT >= 33) {
                        clip.description.extras = PersistableBundle().apply {
                            putBoolean("android.content.extra.IS_SENSITIVE", true)
                        }
                    }
                    clipboard().setPrimaryClip(clip)
                    result.success(true)
                } else if (call.method == "clearClipboard") {
                    val cb = clipboard()
                    if (Build.VERSION.SDK_INT >= 28) {
                        cb.clearPrimaryClip()
                    } else {
                        cb.setPrimaryClip(ClipData.newPlainText("", ""))
                    }
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
        // ACTION_SCREEN_OFF is delivered only to receivers registered at
        // run time; it is a protected system broadcast.
        registerReceiver(screenOff, IntentFilter(Intent.ACTION_SCREEN_OFF))
    }

    private fun clipboard() =
        getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        try {
            unregisterReceiver(screenOff)
        } catch (_: IllegalArgumentException) {
        }
        screen = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
