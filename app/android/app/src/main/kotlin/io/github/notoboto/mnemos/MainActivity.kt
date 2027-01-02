package io.github.notoboto.mnemos

import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.app.UiModeManager
import android.content.IntentFilter
import android.os.Build
import android.os.Bundle
import android.os.PersistableBundle
import android.view.View
import android.view.ViewTreeObserver
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// A FragmentActivity: BiometricPrompt needs one.
class MainActivity : FlutterFragmentActivity() {
    private var screen: MethodChannel? = null
    private var secureSetting = false

    /**
     * The system splash stays until the app has settled on its first
     * screen (requirements 8.4, «Заставка»): no frame of the interface,
     * then an empty one, then the interface again. At most [SPLASH_MAX_MS].
     */
    private var splashDone = false

    /** The bug report's file and the exit reasons (requirements 8.6). */
    private val diag = DiagChannel(this)

    private val alwaysOnline = AlwaysOnlineChannel(this)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val content = findViewById<View>(android.R.id.content)
        content.viewTreeObserver.addOnPreDrawListener(
            object : ViewTreeObserver.OnPreDrawListener {
                override fun onPreDraw(): Boolean {
                    if (!splashDone) return false
                    content.viewTreeObserver.removeOnPreDrawListener(this)
                    return true
                }
            },
        )
        // On the view: dropped with it, no reference to a closed activity
        // (review A of PR 112, М7).
        content.postDelayed(splashTimeout, SPLASH_MAX_MS)
    }

    private val splashTimeout = Runnable { releaseSplash() }

    override fun onDestroy() {
        findViewById<View>(android.R.id.content)?.removeCallbacks(splashTimeout)
        super.onDestroy()
    }

    /**
     * «Назад» on the first screen closes the activity, and Dart with it.
     * «Всегда на связи» needs Dart: then it only goes to the back.
     */
    override fun finish() {
        if (AlwaysOnlineService.running && isTaskRoot) {
            moveTaskToBack(true)
        } else {
            super.finish()
        }
    }

    private fun releaseSplash() {
        if (splashDone) return
        splashDone = true
        findViewById<View>(android.R.id.content)?.invalidate()
    }

    /**
     * The theme chosen in Mnemos for the system's own drawing of the app:
     * the splash at the next start and the bars (Android 13+; requirements
     * 8.2, «Системные панели»). The system keeps it between starts.
     */
    private fun setNightMode(mode: String?) {
        if (Build.VERSION.SDK_INT < 33) return
        val ui = getSystemService(Context.UI_MODE_SERVICE) as UiModeManager
        ui.setApplicationNightMode(
            when (mode) {
                "dark" -> UiModeManager.MODE_NIGHT_YES
                "light" -> UiModeManager.MODE_NIGHT_NO
                else -> UiModeManager.MODE_NIGHT_AUTO
            },
        )
    }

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
        MethodChannel(messenger, DiagChannel.CHANNEL).setMethodCallHandler(diag)
        MethodChannel(messenger, AlwaysOnlineChannel.CHANNEL)
            .setMethodCallHandler(alwaysOnline)
        screen = MethodChannel(messenger, "io.github.notoboto.mnemos/screen")
        // FLAG_SECURE by the setting «Запретить снимки экрана»: no
        // screenshots, and a blank picture in the app switcher.
        MethodChannel(messenger, "io.github.notoboto.mnemos/window")
            .setMethodCallHandler { call, result ->
                if (call.method == "setSecure") {
                    secureSetting = call.arguments == true
                    applySecure()
                    result.success(null)
                } else if (call.method == "firstScreen") {
                    releaseSplash()
                    result.success(null)
                } else if (call.method == "setNightMode") {
                    setNightMode(call.arguments as String?)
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

    private companion object {
        const val SPLASH_MAX_MS = 2500L
    }

    private fun clipboard() =
        getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        try {
            unregisterReceiver(screenOff)
        } catch (_: IllegalArgumentException) {
        }
        screen = null
        // Swiped away or closed by the system: nobody keeps the connection.
        AlwaysOnlineService.stop(this)
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
