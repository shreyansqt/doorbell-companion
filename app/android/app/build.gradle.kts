import java.util.Properties

plugins {
    id("com.android.application")
    id("com.google.gms.google-services")
    id("dev.flutter.flutter-gradle-plugin")
}

val uploadSigning = rootProject.file("key.properties").takeIf { it.isFile }?.let { file ->
    Properties().apply { file.inputStream().use(::load) }
}

val defaultRelayBaseUrl = "https://doorbell-companion.nivadema.workers.dev"
val relayBaseUrl = listOf(
    providers.gradleProperty("RELAY_BASE_URL").orNull,
    providers.gradleProperty("relayBaseUrl").orNull,
    providers.environmentVariable("RELAY_BASE_URL").orNull,
).firstOrNull { !it.isNullOrBlank() }?.trim()?.trimEnd('/') ?: defaultRelayBaseUrl

require(relayBaseUrl.startsWith("https://") || relayBaseUrl.startsWith("http://")) {
    "RELAY_BASE_URL must start with http:// or https:// (got '$relayBaseUrl')"
}
require(!relayBaseUrl.any { it == '"' || it == '\\' || it == '\n' || it == '\r' }) {
    "RELAY_BASE_URL contains invalid characters"
}

android {
    namespace = "nl.niek.doorbellcompanion"
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    externalNativeBuild {
        ndkBuild {
            path = file("src/main/jni/Android.mk")
        }
    }

    buildFeatures {
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "nl.niek.doorbellcompanion"
        minSdk = 27
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        buildConfigField("String", "RELAY_BASE_URL", "\"$relayBaseUrl\"")
    }

    signingConfigs {
        uploadSigning?.let { properties ->
            create("release") {
                storeFile = rootProject.file(properties.getProperty("storeFile"))
                storePassword = properties.getProperty("storePassword")
                keyAlias = properties.getProperty("keyAlias")
                keyPassword = properties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // Local installs and CI APK artifacts can use the debug key.
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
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
    testImplementation("junit:junit:4.13.2")
    implementation("androidx.core:core-telecom:1.1.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    implementation(platform("com.google.firebase:firebase-bom:35.2.0"))
    implementation("com.google.firebase:firebase-messaging")
    implementation("com.squareup.okhttp3:okhttp:5.5.1")
    implementation("io.github.webrtc-sdk:android:150.7871.09")
}
