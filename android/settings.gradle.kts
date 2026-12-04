pluginManagement {
    val flutterSdkPath = run {
        val properties = java.util.Properties()
        file("local.properties").inputStream().use { properties.load(it) }
        val flutterSdkPath = properties.getProperty("flutter.sdk")
        require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
        flutterSdkPath
    }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        // Tencent Nexus public mirror proxies Maven Central and Google Maven.
        maven { url = uri("https://mirrors.cloud.tencent.com/nexus/repository/maven-public/") }
        // Huawei Cloud mirror as the second fallback.
        maven { url = uri("https://repo.huaweicloud.com/repository/maven/") }

        // Official repositories as the final fallback.
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    // Flutter 3.50.1 links against AGP 9 APIs and rejects AGP below 9.1.1.
    id("com.android.application") version "9.1.1" apply false
    // Kotlin Gradle plugin path (android.builtInKotlin=false in gradle.properties).
    id("org.jetbrains.kotlin.android") version "2.4.10" apply false
}

include(":app")