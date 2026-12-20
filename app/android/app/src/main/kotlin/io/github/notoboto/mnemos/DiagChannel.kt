package io.github.notoboto.mnemos

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.activity.result.contract.ActivityResultContracts
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * «io.github.notoboto.mnemos/diag» (requirements 8.6): `exitReasons` for
 * the app's log, `osVersion` (release and API level) for the report's
 * header and `saveText` — the bug report into a file the user places
 * himself with the system's document picker. Mnemos sends it
 * nowhere. Made with the activity (the picker's result is registered
 * before the activity starts).
 */
class DiagChannel(private val activity: FragmentActivity) :
    MethodChannel.MethodCallHandler {
    private var pendingText: String? = null
    private var pendingResult: MethodChannel.Result? = null

    private val picker = activity.registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { picked ->
        val uri = if (picked.resultCode == Activity.RESULT_OK) picked.data?.data else null
        write(uri)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "exitReasons" -> {
                val since = call.argument<Number>("sinceMs")?.toLong() ?: 0L
                result.success(CrashGuard.exitReasons(activity, since))
            }
            // The report's OS line: Dart knows only the firmware's build id.
            "osVersion" -> result.success(
                mapOf("release" to Build.VERSION.RELEASE, "sdk" to Build.VERSION.SDK_INT),
            )
            "saveText" -> {
                val name = call.argument<String>("name")
                val text = call.argument<String>("text")
                if (name == null || text == null || pendingResult != null) {
                    result.success(FAILED)
                    return
                }
                pendingText = text
                pendingResult = result
                val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("text/plain")
                    .putExtra(Intent.EXTRA_TITLE, name)
                try {
                    picker.launch(intent)
                } catch (_: ActivityNotFoundException) {
                    finish(FAILED)
                }
            }
            else -> result.notImplemented()
        }
    }

    /** Writes the waiting text to [uri]; null: the user chose nothing. */
    private fun write(uri: Uri?) {
        val text = pendingText
        if (pendingResult == null || text == null) return // the process was restarted
        if (uri == null) {
            finish(CANCELLED)
            return
        }
        Thread {
            val saved = try {
                val stream = activity.contentResolver.openOutputStream(uri, "wt")
                if (stream == null) {
                    false
                } else {
                    stream.use { it.write(text.toByteArray(Charsets.UTF_8)) }
                    true
                }
            } catch (_: Exception) {
                // IOException, SecurityException, a provider's own error.
                false
            }
            activity.runOnUiThread { finish(if (saved) SAVED else FAILED) }
        }.start()
    }

    private fun finish(outcome: String) {
        val result = pendingResult
        pendingText = null
        pendingResult = null
        result?.success(outcome)
    }

    companion object {
        const val CHANNEL = "io.github.notoboto.mnemos/diag"
        private const val SAVED = "saved"
        private const val CANCELLED = "cancelled"
        private const val FAILED = "failed"
    }
}
