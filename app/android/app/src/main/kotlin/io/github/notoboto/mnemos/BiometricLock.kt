package io.github.notoboto.mnemos

import android.content.pm.ApplicationInfo
import android.os.Build
import android.util.Log
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricManager.Authenticators.BIOMETRIC_STRONG
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.Lifecycle
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Biometrics for the app lock (CRYPTO_SPEC.md 10, requirements 8.5): a
 * Keystore key that only strong biometrics (class 3) opens, used through
 * BiometricPrompt with a CryptoObject. The Dart side keeps the encrypted
 * «bio secret» and its hash; a plain «yes» from the prompt opens nothing.
 *
 * Methods: status → "ready" | "none" (no class 3 biometrics enrolled) |
 * "unsupported" (no hardware); enroll(secret, title, cancel) → {iv, ct};
 * open(iv, ct, title, cancel) → secret; forget().
 * Errors: "cancel", "lockout", "invalidated", "unavailable", "notnow"
 * (the activity is not in front; nothing was shown), "failed".
 */
class BiometricLock(private val activity: FragmentActivity) :
    MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "io.github.notoboto.mnemos/biometric"
        private const val ALIAS = "mnemos.lock.bio"
        private const val STORE = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
    }

    /** Debug builds only; codes and class names, never a value. */
    private fun log(line: String) {
        if (activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0) {
            Log.i("mnemos.bio", line)
        }
    }

    /** One prompt at a time: a second call while one is shown is refused. */
    private var busy = false

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> result.success(status())
            "enroll" -> enroll(call, result)
            "open" -> open(call, result)
            "forget" -> {
                forget()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    // Before Android 10 the library may show its own fingerprint dialog
    // for a CryptoObject (Android 8.x always, some Android 9 phones), which
    // needs an AppCompat theme; MainActivity has none. Biometrics starts at
    // Android 10.
    private fun status(): String =
        if (Build.VERSION.SDK_INT < 29) "unsupported"
        else when (BiometricManager.from(activity).canAuthenticate(BIOMETRIC_STRONG)) {
            BiometricManager.BIOMETRIC_SUCCESS -> "ready"
            BiometricManager.BIOMETRIC_ERROR_NONE_ENROLLED -> "none"
            else -> "unsupported"
        }

    private fun keyStore(): KeyStore = KeyStore.getInstance(STORE).apply { load(null) }

    private fun forget() {
        try {
            val store = keyStore()
            store.deleteEntry(ALIAS)
            log("forget: key left=${store.containsAlias(ALIAS)}")
        } catch (_: Exception) {
        }
    }

    private fun newKey(): SecretKey {
        forget()
        val spec = KeyGenParameterSpec.Builder(
            ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setUserAuthenticationRequired(true)
            .setInvalidatedByBiometricEnrollment(true)
        if (Build.VERSION.SDK_INT >= 30) {
            spec.setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
        } else {
            @Suppress("DEPRECATION")
            spec.setUserAuthenticationValidityDurationSeconds(-1)
        }
        if (Build.VERSION.SDK_INT >= 33) spec.setUnlockedDeviceRequired(true)
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, STORE)
        gen.init(spec.build())
        return gen.generateKey()
    }

    private fun enroll(call: MethodCall, result: MethodChannel.Result) {
        val secret = call.argument<ByteArray>("secret")
        // Before the key is replaced: a second call must not delete the
        // key of a prompt that is up (review).
        if (busy) {
            secret?.fill(0)
            result.error("failed", "busy", null)
            return
        }
        if (secret == null || status() != "ready") {
            result.error("unavailable", null, null)
            return
        }
        val cipher: Cipher
        try {
            cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.ENCRYPT_MODE, newKey())
        } catch (e: Exception) {
            forget()
            secret.fill(0)
            result.error("failed", e.javaClass.simpleName, null)
            return
        }
        prompt(call, cipher, result, wipe = { secret.fill(0) }) { c ->
            mapOf("iv" to c.iv, "ct" to c.doFinal(secret))
        }
    }

    private fun open(call: MethodCall, result: MethodChannel.Result) {
        val iv = call.argument<ByteArray>("iv")
        val ct = call.argument<ByteArray>("ct")
        if (iv == null || ct == null) {
            result.error("failed", "args", null)
            return
        }
        val cipher: Cipher
        try {
            val key = keyStore().getKey(ALIAS, null) as? SecretKey
            if (key == null) {
                result.error("invalidated", "no key", null)
                return
            }
            cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, iv))
        } catch (e: KeyPermanentlyInvalidatedException) {
            // A new fingerprint or face in the system: biometrics is off
            // until the PIN (requirements 8.5).
            forget()
            result.error("invalidated", null, null)
            return
        } catch (e: Exception) {
            result.error("failed", e.javaClass.simpleName, null)
            return
        }
        prompt(call, cipher, result) { c -> c.doFinal(ct) }
    }

    private fun prompt(
        call: MethodCall,
        cipher: Cipher,
        result: MethodChannel.Result,
        wipe: () -> Unit = {},
        use: (Cipher) -> Any,
    ) {
        if (busy) {
            wipe()
            result.error("failed", "busy", null)
            return
        }
        // A prompt asked while the activity is not in front (the screen
        // just went off) is dropped by the library with no callback; answer
        // at once so that nothing waits for it (review).
        if (!activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) ||
            activity.supportFragmentManager.isStateSaved
        ) {
            wipe()
            result.error("notnow", null, null)
            return
        }
        busy = true
        var answered = false
        fun answer(f: () -> Unit) {
            if (answered) return
            answered = true
            busy = false
            wipe()
            f()
        }
        val callback = object : BiometricPrompt.AuthenticationCallback() {
            override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) {
                val c = r.cryptoObject?.cipher
                if (c == null) {
                    answer { result.error("failed", "no cipher", null) }
                    return
                }
                try {
                    val out = use(c)
                    answer {
                        // The codec copies the bytes at once.
                        result.success(out)
                        if (out is ByteArray) out.fill(0)
                    }
                } catch (e: Exception) {
                    log("after the prompt: ${e.javaClass.simpleName}")
                    answer { result.error("failed", e.javaClass.simpleName, null) }
                }
            }

            override fun onAuthenticationError(code: Int, msg: CharSequence) {
                val kind = when (code) {
                    BiometricPrompt.ERROR_USER_CANCELED,
                    BiometricPrompt.ERROR_NEGATIVE_BUTTON,
                    BiometricPrompt.ERROR_CANCELED -> "cancel"
                    BiometricPrompt.ERROR_LOCKOUT,
                    BiometricPrompt.ERROR_LOCKOUT_PERMANENT -> "lockout"
                    BiometricPrompt.ERROR_NO_BIOMETRICS,
                    BiometricPrompt.ERROR_HW_NOT_PRESENT,
                    BiometricPrompt.ERROR_HW_UNAVAILABLE -> "unavailable"
                    else -> "failed"
                }
                log("prompt error $code -> $kind")
                answer { result.error(kind, code.toString(), null) }
            }
            // onAuthenticationFailed: a finger not recognised; the prompt
            // stays and the system counts the tries.
        }
        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle(call.argument<String>("title") ?: "Mnemos")
            .setNegativeButtonText(call.argument<String>("cancel") ?: "PIN")
            .setAllowedAuthenticators(BIOMETRIC_STRONG)
            .setConfirmationRequired(false)
            .build()
        try {
            BiometricPrompt(activity, ContextCompat.getMainExecutor(activity), callback)
                .authenticate(info, BiometricPrompt.CryptoObject(cipher))
        } catch (e: Exception) {
            answer { result.error("failed", e.javaClass.simpleName, null) }
        }
    }
}
