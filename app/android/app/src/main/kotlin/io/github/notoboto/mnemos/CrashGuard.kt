package io.github.notoboto.mnemos

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.os.Process
import java.io.File
import kotlin.system.exitProcess

/**
 * Crashes of the last run for the app's diagnostic log (requirements 8.6;
 * docs/ARCHITECTURE.md, section 6). Nothing personal leaves here
 * (INVARIANTS.md #25): of an exception only class names and stack frames,
 * never its message; of an exit reason only its code, status and time.
 * The Dart side (crash_intake.dart) reads and deletes the mark.
 */
object CrashGuard {
    /** In the app's files folder, where the Dart side keeps `diag/`. */
    private const val DIR = "diag"
    private const val MARK = "native_crash"
    private const val MAX_FRAMES = 24
    private const val MAX_CAUSES = 4
    private const val MAX_EXITS = 16

    @Volatile
    private var installed = false

    /**
     * Writes a mark for every uncaught exception, then hands it to the
     * handler that was there before (the system's: it ends the process).
     */
    fun install(context: Context) {
        if (installed) return
        installed = true
        val mark = File(File(context.applicationContext.filesDir, DIR), MARK)
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                mark.parentFile?.mkdirs()
                mark.writeText(describe(error))
            } catch (_: Throwable) {
                // Out of memory or no disk: the crash goes on unrecorded.
            }
            if (previous != null) {
                previous.uncaughtException(thread, error)
            } else {
                Process.killProcess(Process.myPid())
                exitProcess(10)
            }
        }
    }

    /** Class names and frames «class.method:line»; no message. */
    internal fun describe(error: Throwable): String {
        val out = StringBuilder("mnemos-crash 1 java\n")
        var current: Throwable? = error
        var depth = 0
        while (current != null && depth <= MAX_CAUSES) {
            out.append(if (depth == 0) "ex " else "cause ")
                .append(current.javaClass.name).append('\n')
            for (frame in current.stackTrace.take(MAX_FRAMES)) {
                out.append("at ").append(frame.className).append('.')
                    .append(frame.methodName).append(':')
                    .append(frame.lineNumber).append('\n')
            }
            val cause = current.cause
            current = if (cause === current) null else cause
            depth++
        }
        return out.toString()
    }

    /**
     * Exits of this app's processes after [sinceMs] that were a crash, a
     * native crash, an ANR or a failed start: `reason`, `status` and
     * `timestamp` only — no description, no trace. Empty below Android 11.
     */
    fun exitReasons(context: Context, sinceMs: Long): List<Map<String, Any>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
        return try {
            val manager =
                context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            manager.getHistoricalProcessExitReasons(null, 0, MAX_EXITS)
                .filter { it.timestamp > sinceMs && it.reason in REASONS }
                .map {
                    mapOf(
                        "reason" to it.reason,
                        "status" to it.status,
                        "timestamp" to it.timestamp,
                    )
                }
        } catch (_: RuntimeException) {
            emptyList()
        }
    }

    private val REASONS = setOf(
        ApplicationExitInfo.REASON_CRASH,
        ApplicationExitInfo.REASON_CRASH_NATIVE,
        ApplicationExitInfo.REASON_ANR,
        ApplicationExitInfo.REASON_INITIALIZATION_FAILURE,
    )
}
