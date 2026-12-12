plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "org.openlabs.conversationfit"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        // flutter_local_notifications needs java.time on older Android.
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "org.openlabs.conversationfit"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // Use the shared debug keystore when available to allow reinstalls without
    // INSTALL_FAILED_UPDATE_INCOMPATIBLE. Production signing uses a separate key.
    signingConfigs {
        getByName("debug") {
            // The shared keystore is not in the public mirror; without it
            // Gradle uses the machine's default debug key.
            val shared = file("../keystores/debug.keystore")
            if (shared.exists()) {
                storeFile = shared
                storePassword = "android"
                keyAlias = "androiddebugkey"
                keyPassword = "android"
            }
        }
        // Production key for store builds. Only set up when the build
        // environment exports CFIT_KEYSTORE_PATH and the three
        // secrets; every other build keeps the debug key so installs over
        // existing test data keep working.
        System.getenv("CFIT_KEYSTORE_PATH")?.takeIf { it.isNotBlank() }?.let { path ->
            create("production") {
                storeFile = file(path)
                storePassword = System.getenv("CFIT_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("CFIT_KEY_ALIAS")
                keyPassword = System.getenv("CFIT_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            // The production key when the publish job provides it, else the
            // configured debug key (see the signingConfigs note above).
            signingConfig = signingConfigs.findByName("production")
                ?: signingConfigs.getByName("debug")

            // R8 can remove classes resolved by name through JNI, causing
            // runtime crashes. Keep shrinking disabled for release builds.
            isMinifyEnabled = false
            isShrinkResources = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
