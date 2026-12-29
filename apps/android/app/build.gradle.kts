import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}
// Yo-App "android/<build>": the build's UTC minute (YYYYMMDDHHMM) as iOS and the CLI; CI sets YO_BUILD, a local build
// takes the minute it is configured in.
val yoBuild = providers.environmentVariable("YO_BUILD").getOrElse(
    DateTimeFormatter.ofPattern("yyyyMMddHHmm").withZone(ZoneOffset.UTC).format(Instant.now()))
    .also { require(Regex("\\d{12}").matches(it)) { "YO_BUILD '$it' is not YYYYMMDDHHMM" } }
// The release version: version.properties (the last release's, bumped by dev/release.sh and release.yml) is what
// plain Gradle builds, as F-Droid does from a release tag. CI's -PyoVersionCode/-PyoVersionName override it for Play
// and the GitHub floss APK, whose code is the rising minute stamp (Play's codes only rise).
val versionFile = Properties().apply { rootProject.file("version.properties").inputStream().use { load(it) } }
val yoVersionCode = providers.gradleProperty("yoVersionCode").map(String::toInt)
    .getOrElse(versionFile.getProperty("versionCode").toInt())
val yoVersionName = providers.gradleProperty("yoVersionName").getOrElse(versionFile.getProperty("versionName"))
// The install source of the floss flavor ("fdroid" for plain Gradle, as F-Droid builds; CI passes -PyoSource=github
// for the GitHub release APK). The play flavor always reports "play".
val yoSource = providers.gradleProperty("yoSource").getOrElse("fdroid")
    .also { require(it == "fdroid" || it == "github") { "yoSource '$it' is not fdroid or github" } }
// Firebase normally gets these resources from the Google Services plugin. Emit them only when google-services.json
// (ignored: CI writes it from the secret GOOGLE_SERVICES_JSON, a dev copies it; README: Push) is present, so builds
// without Firebase use the same variant. Each variant takes the client of its own package: release app.justyo.android,
// debug app.justyo.android.dev.
val deviceSoak = providers.gradleProperty("yoDeviceSoak").map(String::toBoolean).getOrElse(false)
val firebaseConfig = layout.projectDirectory.file("google-services.json")
val firebaseJson = if (deviceSoak) null else providers.fileContents(firebaseConfig).asText.orNull
fun firebaseResources(applicationId: String): Map<String, String> {
    val data = groovy.json.JsonSlurper().parseText(firebaseJson ?: return emptyMap()) as Map<*, *>
    val project = data["project_info"] as Map<*, *>
    val client = (data["client"] as List<*>).filterIsInstance<Map<*, *>>().firstOrNull {
        val info = it["client_info"] as Map<*, *>
        (info["android_client_info"] as Map<*, *>)["package_name"] == applicationId
    } ?: error("google-services.json does not contain an Android client for $applicationId")
    val info = client["client_info"] as Map<*, *>
    val apiKey = (client["api_key"] as List<*>).first() as Map<*, *>
    return mapOf(
        "google_app_id" to info["mobilesdk_app_id"],
        "gcm_defaultSenderId" to project["project_number"],
        "project_id" to project["project_id"],
        "google_api_key" to apiKey["current_key"],
    ).mapValues { (_, value) -> requireNotNull(value).toString() }
}
android {
    namespace = "app.justyo.android"
    // 37.2: Compose 1.13 (BOM 2026.11.01) compiles only against 37.1 or later.
    compileSdk { version = release(37) { minorApiLevel = 2 } }
    buildToolsVersion = "37.0.0"
    defaultConfig {
        applicationId = "app.justyo.android"
        manifestPlaceholders["yoAppLabel"] = "Yo"
        minSdk = 33
        targetSdk = 37
        // Photos through Android's own decoders and encoders, on an emulator: how to run it says the class.
        testInstrumentationRunner = "app.justyo.android.PhotosOnDevice"
        versionCode = yoVersionCode
        versionName = yoVersionName
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }
        buildConfigField("String", "HUB", "\"https://dev.justyo.app\"")  // debug and the device QA build: the dev hub
        // Debug and QA builds say "android/0<build>": digits (OyIP 4.1), 13 of them, not a Play build's minute, so the
        // admin never takes one as the newest; min_build compares its minute.
        buildConfigField("String", "YO_APP", "\"android/0$yoBuild\"")
        buildConfigField("String", "YO_BUILD", "\"$yoBuild\"")
        // A release's version (the tag, "1.0.0-RC36"), sent after the build in Yo-App (spec 4.1); other builds: "",
        // except the floss release, which F-Droid builds from a release tag with plain Gradle: version.properties'.
        buildConfigField("String", "YO_VERSION", "\"${providers.gradleProperty("yoVersionName").getOrElse("")}\"")
    }
    buildFeatures { compose = true; buildConfig = true; resValues = true }
    // Settings' languages (#39) for Android's per-app language: AGP lists the res/values-<code> folders
    // (res/resources.properties names the default's language).
    androidResources { generateLocaleConfig = true }
    // Look › Language picks a language the phone may not have (#39): Play delivers every language's resources (no
    // per-language splits; Settings' texts are small), else a chosen language would find none of its strings.
    bundle { language { enableSplit = false } }
    signingConfigs {
        // The Play upload key (Play App Signing holds the app signing key): keystore.properties next to settings.gradle.kts
        // (ignored, never checked in) or, in CI, YO_UPLOAD_* from the environment `play`. Without either the release is unsigned.
        val local = rootProject.file("keystore.properties").takeIf { it.isFile }
            ?.let { file -> Properties().apply { file.inputStream().use { load(it) } } }
        val setting = { key: String -> local?.getProperty(key) ?: System.getenv("YO_UPLOAD_" + key.uppercase()) }
        if (setting("storeFile") != null) create("upload") {
            storeFile = file(setting("storeFile")!!)
            storePassword = setting("storePassword")
            keyAlias = setting("keyAlias")
            keyPassword = setting("keyPassword")
        }
    }
    flavorDimensions += "store"
    productFlavors {
        create("play") {
            dimension = "store"
            signingConfig = signingConfigs.findByName("upload")
            buildConfigField("boolean", "FLOSS", "false")
            buildConfigField("String", "SOURCE", "\"play\"")
        }
        create("floss") {
            dimension = "store"
            applicationIdSuffix = ".floss"
            buildConfigField("boolean", "FLOSS", "true")
            buildConfigField("String", "SOURCE", "\"$yoSource\"")
        }
    }
    buildTypes {
        debug { applicationIdSuffix = ".dev" }
        release {
            optimization { enable = true }
            proguardFiles("proguard-rules.pro")
            // The store app talks to the live hub, as the iOS App Store and TestFlight build; Hub.kt has its pins.
            if (!deviceSoak) buildConfigField("String", "HUB", "\"https://hub.justyo.app\"")
            if (!deviceSoak) buildConfigField("String", "YO_APP", "\"android/$yoBuild\"")
        }
    }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_21; targetCompatibility = JavaVersion.VERSION_21 }
    sourceSets["main"].java.directories.add("build/generated/yo")
    sourceSets["androidTest"].assets.directories.add("src/test/resources/photos")
    sourceSets["main"].jniLibs.directories.add("build/rustJniLibs")
    packaging { jniLibs { useLegacyPackaging = true } }
    lint { warningsAsErrors = true; abortOnError = true }
}
val buildCore = tasks.register<Exec>("buildCore") {
    workingDir(rootDir)
    commandLine("bash", "dev/core.sh")
    inputs.files(fileTree(rootProject.file("../../core")) { exclude("tests/**") }, rootProject.file("../../Cargo.lock"), rootProject.file("../../Cargo.toml"), rootProject.file("dev/core.sh"), rootProject.file("dev/uniffi.toml"), rootProject.file("dev/fix-bindings.py"))
    outputs.dirs(file("build/generated/yo"), file("build/rustJniLibs"))
    // CI builds (or restores) the core once in a step before Gradle and passes -PyoCorePrebuilt; plain Gradle, as
    // F-Droid runs it, builds the core here.
    val prebuilt = providers.gradleProperty("yoCorePrebuilt").isPresent
    onlyIf("the core is not prebuilt (-PyoCorePrebuilt)") { !prebuilt }
}
tasks.named("preBuild") { dependsOn(buildCore) }
dependencies {
    implementation("androidx.core:core-ktx:1.20.0")
    implementation("androidx.heifwriter:heifwriter:1.2.0")
    implementation("androidx.glance:glance-appwidget:1.2.0")
    implementation("androidx.work:work-runtime-ktx:2.12.0")
    "playImplementation"("com.google.android.play:integrity:1.7.0")
    // The invite a justyo.co/NAME Play link carries, read once on the first start (none in F-Droid's build).
    "playImplementation"("com.android.installreferrer:installreferrer:2.2")
    "playImplementation"("com.google.firebase:firebase-messaging:26.0.3")
    "flossImplementation"("org.unifiedpush.android:connector:3.3.6")
    // HTTP/3 to the hub: Cronet from Google Play services behind OkHttp (Quic.kt); the floss build stays on OkHttp.
    "playImplementation"("com.google.android.gms:play-services-cronet:18.1.1")
    "playImplementation"("com.google.net.cronet:cronet-okhttp:0.1.2")
    implementation(platform("androidx.compose:compose-bom:2026.12.00"))
    implementation("androidx.activity:activity-compose:1.13.1")
    implementation("androidx.compose.material3:material3:1.5.0")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("androidx.compose.ui:ui-tooling-preview")
    debugImplementation("androidx.compose.ui:ui-tooling")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.11.1")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.11.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
    implementation("net.java.dev.jna:jna:5.19.1@aar")
    implementation("com.squareup.okhttp3:okhttp:5.5.1")
    implementation("androidx.credentials:credentials:1.6.0")
    "playImplementation"("androidx.credentials:credentials-play-services-auth:1.6.0")
    "playImplementation"("com.google.android.gms:play-services-auth-blockstore:16.4.0")
    implementation("androidx.camera:camera-camera2:1.7.0")
    implementation("androidx.camera:camera-lifecycle:1.7.0")
    implementation("androidx.camera:camera-view:1.7.0")
    implementation("androidx.camera:camera-video:1.7.0")
    implementation("com.google.zxing:core:3.6.0")
    implementation("androidx.exifinterface:exifinterface:1.4.2")
    implementation("androidx.media3:media3-transformer:1.11.2")
    implementation("androidx.media3:media3-effect:1.11.2")
    testRuntimeOnly("net.java.dev.jna:jna:5.19.1@jar")
    testImplementation("junit:junit:4.13.2")
    // Android has its own; the stubs the unit tests run against only throw.
    testImplementation("org.json:json:20261213")
}
androidComponents {
    beforeVariants(selector().withFlavor("store" to "floss")) { if (deviceSoak) it.enable = false }
    onVariants { variant ->
        val play = variant.flavorName == "play"
        if (deviceSoak) {
            variant.applicationId.set("app.justyo.android.dev.soak")
            variant.manifestPlaceholders.put("yoAppLabel", "Yo Device QA")
        } else if (variant.buildType == "debug") {
            variant.manifestPlaceholders.put("yoAppLabel", if (play) "Yo Dev" else "Yo Dev FLOSS")
        }
        variant.resValues.put(variant.makeResValueKey("string", "shortcut_target_package"),
            variant.applicationId.map { com.android.build.api.variant.ResValue(it) })
        if (play) variant.resValues.putAll(variant.applicationId.map { id ->
            firebaseResources(id).map { (key, value) ->
                variant.makeResValueKey("string", key) to com.android.build.api.variant.ResValue(value)
            }.toMap()
        })
        variant.sources.kotlin?.addStaticSourceDirectory("build/generated/yo")
        if (!play && variant.buildType == "release") variant.buildConfigFields?.put("YO_VERSION",
            com.android.build.api.variant.BuildConfigField("String", "\"$yoVersionName\"", null))
    }
}
tasks.withType<Test>().configureEach {
    systemProperty("jna.library.path", rootProject.file("../../target/android/debug").absolutePath)
    val smoke = providers.environmentVariable("YO_DEV_SMOKE").orElse("0")
    inputs.property("devHubSmoke", smoke)
    environment("YO_DEV_SMOKE", smoke.get())
}
val licenseAssets = tasks.register<Exec>("licenseAssets") {
    workingDir(rootDir)
    commandLine("bash", "dev/licenses.sh")
    inputs.files(rootProject.file("../../Cargo.lock"), rootProject.file("dev/licenses.sh"), rootProject.file("dev/rust-licenses.py"))
    outputs.dir(file("build/license-assets"))
}
android.sourceSets["main"].assets.directories.add("build/license-assets")
tasks.named("preBuild") { dependsOn(licenseAssets) }

// Package the actual resolved runtime inventory, inherited POM licenses and embedded notices.
for (flavor in listOf("play", "floss")) {
    val runtimeCoordinates = providers.provider {
        configurations.getByName("${flavor}ReleaseRuntimeClasspath").incoming.resolutionResult.allComponents
            .mapNotNull { it.id as? org.gradle.api.artifacts.component.ModuleComponentIdentifier }
            .map { "${it.group}:${it.module}:${it.version}" }.distinct().sorted()
    }
    val dir = "maven-license-assets/$flavor"
    val notices = tasks.register<Exec>("${flavor}MavenLicenseAssets") {
        val coordinates = layout.buildDirectory.file("$flavor-runtime-coordinates.txt").get().asFile
        inputs.property("coordinates", runtimeCoordinates)
        inputs.file(rootProject.file("dev/maven-licenses.py"))
        outputs.dir(layout.buildDirectory.dir(dir))
        doFirst { coordinates.writeText(runtimeCoordinates.get().joinToString("\n")) }
        commandLine("python3", rootProject.file("dev/maven-licenses.py"), gradle.gradleUserHomeDir,
            coordinates, layout.buildDirectory.file("$dir/Maven-Licenses.txt").get().asFile)
    }
    android.sourceSets[flavor].assets.directories.add("build/$dir")
    androidComponents.onVariants(androidComponents.selector().withFlavor("store" to flavor)) {
        it.lifecycleTasks.registerPreBuild(notices)
    }
}
