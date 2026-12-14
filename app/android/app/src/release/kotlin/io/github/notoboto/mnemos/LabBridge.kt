package io.github.notoboto.mnemos

import android.app.Activity
import io.flutter.embedding.engine.FlutterEngine

/** Release builds have no Lab (plan/STAGE_01.md). */
object LabBridge {
    @Suppress("UNUSED_PARAMETER")
    fun attach(activity: Activity, engine: FlutterEngine) = Unit
}
