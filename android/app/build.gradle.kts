import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing material, from `android/key.properties` or the environment.
//
// Until now `release` reused `signingConfigs["debug"]`, so every published APK
// carried the stock debug identity: alias `androiddebugkey`, store password
// `android`, DN `CN=Android Debug`. The private key is generated per machine,
// so it is not a *publicly known* key — but the file was then copied into the
// `ANDROID_DEBUG_KEYSTORE_B64` secret purely so CI APKs would install over
// locally built ones, which pins the project's whole update identity to a
// throwaway key whose unlock material is a documented constant. Play Store
// refuses debug-signed uploads outright, and there is no rotation story: lose
// that file and nobody can ship an update that installs over an existing one.
//
// Both sources are optional so `flutter run --release` still works on a laptop
// with nothing configured — it falls back to debug and says so, loudly.
//
// Switching an installed app from the debug key to a release key changes its
// signature, so the first release-signed APK needs an uninstall first. See
// docs/RELEASE.md.
val keystorePropsFile = rootProject.file("key.properties")
val keystoreProps = Properties().apply {
    if (keystorePropsFile.exists()) {
        keystorePropsFile.inputStream().use { load(it) }
    }
}

fun signingValue(propKey: String, envKey: String): String? =
    (keystoreProps.getProperty(propKey) ?: System.getenv(envKey))
        ?.takeIf { it.isNotBlank() }

val releaseStorePath = signingValue("storeFile", "ANDROID_KEYSTORE_PATH")
val releaseStorePassword = signingValue("storePassword", "ANDROID_KEYSTORE_PASSWORD")
val releaseKeyAlias = signingValue("keyAlias", "ANDROID_KEY_ALIAS")
val releaseKeyPassword = signingValue("keyPassword", "ANDROID_KEY_PASSWORD")
val releaseKeystore = releaseStorePath?.let { rootProject.file(it) }

val hasReleaseSigning = releaseKeystore != null &&
    releaseKeystore.exists() &&
    releaseStorePassword != null &&
    releaseKeyAlias != null &&
    releaseKeyPassword != null

if (!hasReleaseSigning) {
    // logger.error, not logger.warn: `flutter build apk` filters Gradle's
    // stdout and drops WARN lines entirely, so a warning here would only be
    // visible under `gradlew assembleRelease` — i.e. never, for the one person
    // who needs to read it.
    logger.error(
        "\n**********************************************************************\n" +
            "AgentHorde: no release keystore found — release builds will be signed\n" +
            "with the DEBUG key. Fine for `flutter run --release` on your own\n" +
            "machine; never ship it. Set ANDROID_KEYSTORE_PATH /\n" +
            "ANDROID_KEYSTORE_PASSWORD / ANDROID_KEY_ALIAS / ANDROID_KEY_PASSWORD,\n" +
            "or write android/key.properties. See docs/RELEASE.md.\n" +
            "**********************************************************************\n",
    )
}

android {
    namespace = "com.agenticphone.agentic_phone"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.agenticphone.agentic_phone"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Both come from pubspec's `version:`, which CI overrides per tag with
        // --build-name/--build-number. They read 1 / 0.1.0 only when pubspec
        // does.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        multiDexEnabled = true
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = releaseKeystore
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}

flutter {
    source = "../.."
}
