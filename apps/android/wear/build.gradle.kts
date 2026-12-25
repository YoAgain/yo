import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

// Same UTC minute stamp as app/build.gradle.kts: Yo-App is "yo/wearos/0<build>" or "yo/wearos/<build>".
val yoBuild = providers.environmentVariable("YO_BUILD").getOrElse(
    DateTimeFormatter.ofPattern("yyyyMMddHHmm").withZone(ZoneOffset.UTC).format(Instant.now()),
).also { require(Regex("\\d{12}").matches(it)) { "YO_BUILD '$it' is not YYYYMMDDHHMM" } }

val versionFile = Properties().apply { rootProject.file("version.properties").inputStream().use { load(it) } }
val yoVersionCode = providers.gradleProperty("yoVersionCode").map(String::toInt)
    .getOrElse(versionFile.getProperty("versionCode").toInt())
val yoVersionName = providers.gradleProperty("yoVersionName").getOrElse(versionFile.getProperty("versionName"))

android {
    namespace = "app.justyo.android"
    compileSdk { version = release(37) { minorApiLevel = 2 } }
    buildToolsVersion = "37.0.0"
    defaultConfig {
        applicationId = "app.justyo.android"
        minSdk = 34
        targetSdk = 37
        versionCode = yoVersionCode
        versionName = yoVersionName
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
        buildConfigField("String", "HUB", "\"https://dev.justyo.app\"")
        // As the phone's "android/0<build>": PLATFORM/BUILD, digits (OyIP 4.1), never taken for a release's minute;
        // Transport.kt's yoAppWire puts the app in front, "yo/wearos/0<build>" on the wire.
        buildConfigField("String", "YO_APP", "\"wearos/0$yoBuild\"")
        buildConfigField("String", "YO_VERSION", "\"${providers.gradleProperty("yoVersionName").getOrElse("")}\"")
        buildConfigField("String", "SOURCE", "\"\"")
    }
    buildFeatures { compose = true; buildConfig = true }
    buildTypes {
        debug {
            applicationIdSuffix = ".dev"
            // A local test hub for the emulator (-PyoWearHub=http://10.0.2.2:PORT; adb settings yo_direct 1 and the
            // hub's pins, MainActivity.kt): debug builds only, cleartext to 10.0.2.2 only (src/debug). Before Oy v0.8.0
            // only: from then on a hub refuses direct requests, and the app has no OHTTP pin for a local one.
            providers.gradleProperty("yoWearHub").orNull?.let { buildConfigField("String", "HUB", "\"$it\"") }
        }
        release {
            buildConfigField("String", "HUB", "\"https://hub.justyo.app\"")
            buildConfigField("String", "YO_APP", "\"wearos/$yoBuild\"")
        }
    }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_21; targetCompatibility = JavaVersion.VERSION_21 }
    sourceSets["main"].java.directories.add("build/generated/phoneShared")
    sourceSets["main"].java.directories.add("../app/build/generated/yo")
    sourceSets["main"].jniLibs.directories.add("../app/build/rustJniLibs")
    packaging { jniLibs { useLegacyPackaging = true } }
}

androidComponents {
    onVariants { variant ->
        variant.sources.kotlin?.addStaticSourceDirectory("build/generated/phoneShared")
        variant.sources.kotlin?.addStaticSourceDirectory("../app/build/generated/yo")
    }
}

// The phone app's hub, transport and state storage, compiled here as they are: copied at build time, never edited, so
// the phone app keeps its files and its builds unchanged. Their phone-only hooks are stubbed in SharedStubs.kt.
val phoneFiles = listOf("Hub.kt", "HubLines.kt", "Transport.kt", "UploadRace.kt", "UploadBody.kt", "Storage.kt")
val phoneDir = rootProject.file("app/src/main/java/app/justyo/android")
val phoneShared = tasks.register<Sync>("phoneShared") {
    // A file renamed or moved in the phone app fails here, not with a quietly missing copy.
    doFirst { phoneFiles.filterNot { phoneDir.resolve(it).isFile }.let { check(it.isEmpty()) { "phone files gone: $it" } } }
    from(phoneDir) { include(phoneFiles) }
    into(layout.buildDirectory.dir("generated/phoneShared/app/justyo/android"))
}

tasks.named("preBuild") { dependsOn(":app:buildCore", phoneShared) }

dependencies {
    implementation(platform("androidx.compose:compose-bom:2026.12.00"))
    implementation("androidx.activity:activity-compose:1.13.1")
    implementation("androidx.wear.compose:compose-material3:1.7.2")
    implementation("androidx.wear.compose:compose-foundation:1.7.2")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
    implementation("net.java.dev.jna:jna:5.19.1@aar")
    implementation("com.squareup.okhttp3:okhttp:5.5.1")
    implementation("com.google.zxing:core:3.6.0")
}
