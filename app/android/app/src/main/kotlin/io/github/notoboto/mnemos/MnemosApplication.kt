package io.github.notoboto.mnemos

import android.app.Application

/** Every process of the app starts here, also one without an activity. */
class MnemosApplication : Application() {
    override fun onCreate() {
        // First: a crash of the start itself is recorded too.
        CrashGuard.install(this)
        super.onCreate()
    }
}
