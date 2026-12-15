package io.github.notoboto.mnemos

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var screen: MethodChannel? = null
    private var secureSetting = false
    private var recentsHidden = false

    private fun applySecure() {
        val on = secureSetting || (recentsHidden && Build.VERSION.SDK_INT < 33)
        if (on) {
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
                    // a call for it; older ones get FLAG_SECURE.
                    recentsHidden = call.arguments == true
                    if (Build.VERSION.SDK_INT >= 33) {
                        setRecentsScreenshotEnabled(!recentsHidden)
                    }
                    applySecure()
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
        // ACTION_SCREEN_OFF is delivered only to receivers registered at
        // run time; it is a protected system broadcast.
        registerReceiver(screenOff, IntentFilter(Intent.ACTION_SCREEN_OFF))
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        try {
            unregisterReceiver(screenOff)
        } catch (_: IllegalArgumentException) {
        }
        screen = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
