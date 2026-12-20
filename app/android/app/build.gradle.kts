import java.util.Base64

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// The app's test backend (`--dart-define=MNEMOS_TEST_BACKEND=inmemory`,
// debug builds only; docs/ARCHITECTURE.md, section 10) is another app on
// Android: its own data folder and its own key store, never the real app's
// (review A of PR 129, 1). Flutter hands the definitions to Gradle base64,
// comma-separated; the Dart side checks the id at start
// (testBackendAndroidId in lib/src/testing/test_backend.dart).
val testBackend = (project.findProperty("dart-defines") as String?)
    .orEmpty()
    .split(",")
    .filter { it.isNotEmpty() }
    .any { String(Base64.getDecoder().decode(it)) == "MNEMOS_TEST_BACKEND=inmemory" }

android {
    namespace = "io.github.notoboto.mnemos"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "io.github.notoboto.mnemos"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 26 // Android 8.0, MNEMOS_REQUIREMENTS.md §2
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        debug {
            if (testBackend) {
                applicationIdSuffix = ".testbackend"
            }
        }
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // BiometricPrompt with a CryptoObject for the app lock (CRYPTO_SPEC.md
    // 10); measured size in plan/PROGRESS.md.
    implementation("androidx.biometric:biometric:1.1.0")
}
