package io.github.notoboto.mnemos

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // The Lab bridge exists in debug and profile builds; release has a no-op.
        LabBridge.attach(this, flutterEngine)
    }
}
