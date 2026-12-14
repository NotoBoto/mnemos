package io.github.notoboto.mnemos.lab

import android.Manifest
import android.app.Activity
import android.content.ContentUris
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.MediaStore
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest

/**
 * Native side of the Lab (plan/STAGE_01.md), debug and profile builds only
 * (src/lab is added to those source sets in build.gradle.kts).
 */
object LabBridge {
    fun attach(activity: Activity, engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, "mnemos/lab")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "intentArgs" ->
                            result.success(activity.intent?.getStringExtra("lab_args"))
                        "readImage" -> result.success(
                            readImage(
                                activity,
                                call.argument<String>("name")!!,
                                call.argument<Boolean>("original") == true,
                            ),
                        )
                        "startKeepAlive" -> {
                            val i = Intent(activity, LabKeepAliveService::class.java)
                            activity.startForegroundService(i)
                            result.success(LabKeepAliveService.status(activity))
                        }
                        "stopKeepAlive" -> {
                            activity.stopService(
                                Intent(activity, LabKeepAliveService::class.java),
                            )
                            result.success(LabKeepAliveService.status(activity))
                        }
                        "keepAliveStatus" ->
                            result.success(LabKeepAliveService.status(activity))
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("lab", e.toString(), null)
                }
            }
    }

    /**
     * Check 17: reads an image found by its display name through MediaStore,
     * with setRequireOriginal() or without, and returns the SHA-256 of the
     * bytes. The file name is test data pushed by tools/lab/c17.sh.
     */
    private fun readImage(activity: Activity, name: String, original: Boolean): Map<String, Any?> {
        val permission = activity.checkSelfPermission(
            Manifest.permission.ACCESS_MEDIA_LOCATION,
        ) == PackageManager.PERMISSION_GRANTED
        val resolver = activity.contentResolver
        val collection = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val id = resolver.query(
            collection,
            arrayOf(MediaStore.Images.Media._ID),
            "${MediaStore.Images.Media.DISPLAY_NAME} = ?",
            arrayOf(name),
            null,
        )?.use { c -> if (c.moveToFirst()) c.getLong(0) else null }
            ?: return mapOf("error" to "not found", "location_permission" to permission)
        var uri = ContentUris.withAppendedId(collection, id)
        val result = mutableMapOf<String, Any?>(
            "location_permission" to permission,
            "require_original" to original,
        )
        try {
            if (original && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                uri = MediaStore.setRequireOriginal(uri)
            }
            val digest = MessageDigest.getInstance("SHA-256")
            var size = 0L
            resolver.openInputStream(uri)!!.use { input ->
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    digest.update(buf, 0, n)
                    size += n
                }
            }
            result["size"] = size
            result["sha256"] = digest.digest().joinToString("") { "%02x".format(it) }
        } catch (e: Exception) {
            // Without ACCESS_MEDIA_LOCATION, Android 16 throws
            // UnsupportedOperationException for setRequireOriginal().
            result["error"] = e.javaClass.simpleName
        }
        return result
    }
}
