plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.tankxu.aether"
    compileSdk = 36

    defaultConfig {
        applicationId = "com.tankxu.aether"
        minSdk = 29 // Android 10
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"
    }

    // 正式签名：从环境变量读取，本地不设置时 release 包不签名
    val releaseKeystore = System.getenv("AETHER_KEYSTORE_FILE")
    signingConfigs {
        if (releaseKeystore != null) {
            create("release") {
                storeFile = file(releaseKeystore)
                storePassword = System.getenv("AETHER_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("AETHER_KEY_ALIAS") ?: "aethertv"
                keyPassword = System.getenv("AETHER_KEY_PASSWORD") ?: System.getenv("AETHER_KEYSTORE_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            if (releaseKeystore != null) signingConfig = signingConfigs.getByName("release")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
    buildFeatures.buildConfig = true

    // 网页注入脚本和 iOS 版共用一份：直接从 ../Aether/Resources 打包进 assets/shared
    sourceSets["main"].assets.srcDir(layout.buildDirectory.dir("generated/sharedAssets"))
}

val copySharedScripts by tasks.registering(Copy::class) {
    from("../../Aether/Resources") {
        include("aether-player.js", "aether-chrome.js", "*.lproj/Localizable.strings")
    }
    into(layout.buildDirectory.dir("generated/sharedAssets/shared"))
}
tasks.named("preBuild") { dependsOn(copySharedScripts) }

dependencies {
    // AndroidX WebKit：document-start 注入、所有 frame 的消息通道、多个人资料（Profile）
    implementation("androidx.webkit:webkit:1.12.1")
    implementation("androidx.core:core-ktx:1.13.1")
}
