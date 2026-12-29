plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.example.agrimetrics"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "org.agrimetrics.mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    val releaseStore = providers.environmentVariable("AGRIMETRICS_KEYSTORE").orNull
    val releaseAlias = providers.environmentVariable("AGRIMETRICS_KEY_ALIAS").orNull
    val releaseStorePassword = providers.environmentVariable("AGRIMETRICS_STORE_PASSWORD").orNull
    val releaseKeyPassword = providers.environmentVariable("AGRIMETRICS_KEY_PASSWORD").orNull
    if (releaseStore != null && releaseAlias != null && releaseStorePassword != null && releaseKeyPassword != null) {
        signingConfigs {
            create("agrimetricsRelease") {
                storeFile = file(releaseStore)
                keyAlias = releaseAlias
                storePassword = releaseStorePassword
                keyPassword = releaseKeyPassword
            }
        }
    }
    buildTypes {
        release {
            if (releaseStore != null && releaseAlias != null && releaseStorePassword != null && releaseKeyPassword != null) {
                signingConfig = signingConfigs.getByName("agrimetricsRelease")
            }
        }
    }
}

flutter {
    source = "../.."
}
