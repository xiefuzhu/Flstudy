import java.io.File
import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}

fun signingProp(propKey: String, envKey: String): String? =
    (keystoreProperties.getProperty(propKey) ?: System.getenv(envKey))?.trim()?.takeIf { it.isNotEmpty() }

val releaseStoreFilePath = signingProp("storeFile", "ANDROID_KEYSTORE_PATH")
val releaseStorePassword = signingProp("storePassword", "ANDROID_KEYSTORE_PASSWORD")
val releaseKeyAlias = signingProp("keyAlias", "ANDROID_KEY_ALIAS")
val releaseKeyPassword = signingProp("keyPassword", "ANDROID_KEY_PASSWORD")
val resolvedReleaseStoreFile = releaseStoreFilePath?.let { path ->
    val raw = File(path)
    if (raw.isAbsolute) raw else rootProject.file(path)
}
val hasReleaseSigning =
    resolvedReleaseStoreFile != null &&
    resolvedReleaseStoreFile.exists() &&
    releaseStorePassword != null &&
    releaseKeyAlias != null &&
    releaseKeyPassword != null

val requireReleaseSigning =
    System.getenv("CI").equals("true", ignoreCase = true) ||
    project.hasProperty("requireReleaseSigning")

if (requireReleaseSigning && !hasReleaseSigning) {
    gradle.taskGraph.whenReady {
        val buildingRelease = allTasks.any { it.name.contains("Release", ignoreCase = true) }
        if (buildingRelease) {
            throw GradleException(
                "缺少稳定的 Android Release 签名配置，已中止构建以防止后续无法覆盖安装。" +
                    "请配置 android/key.properties 或设置环境变量 " +
                    "ANDROID_KEYSTORE_PATH / ANDROID_KEYSTORE_PASSWORD / ANDROID_KEY_ALIAS / ANDROID_KEY_PASSWORD。"
            )
        }
    }
}

android {
    namespace = "dev.flstudy"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.flstudy"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // 仅保留 arm64-v8a，剔除 armeabi-v7a / x86 / x86_64 冗余原生库
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
    }

    // 仅保留中文与英文语言资源，裁剪第三方依赖附带的其余几十种语言包
    androidResources {
        localeFilters += listOf("zh", "en")
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                storeFile = resolvedReleaseStoreFile
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
                enableV1Signing = false
                enableV2Signing = true
                enableV3Signing = true
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                logger.warn("[Flstudy] 未检测到 android/key.properties，本地 Release 临时回退为 debug 签名（正式发布请先运行 tool/setup_android_signing.ps1）。")
                signingConfigs.getByName("debug")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    packaging {
        resources {
            excludes += setOf(
                "META-INF/LICENSE*",
                "META-INF/NOTICE*",
                "META-INF/AL2.0",
                "META-INF/LGPL2.1",
                "META-INF/*.kotlin_module",
                "META-INF/com/android/build/gradle/**",
                "kotlin-tooling-metadata.json",
                "DebugProbesKt.bin",
            )
        }
        jniLibs {
            // 对 APK 内的 .so 开启 DEFLATE 压缩，显著减小最终下载安装包体积
            useLegacyPackaging = true
            // 彻底排除第三方原生插件（如 jni）自带的非 arm64-v8a 切片
            excludes += setOf(
                "lib/armeabi-v7a/**",
                "lib/armeabi/**",
                "lib/x86/**",
                "lib/x86_64/**",
                "lib/mips/**",
                "lib/mips64/**",
            )
        }
    }
}

// 剔除仅 Windows 桌面端使用的 Mermaid WebView2 脚本（约 3.6MB）与托盘图标，避免打进 Android APK
// Flutter 3.50 通过 copyFlutterAssetsRelease 变换 SingleArtifact.ASSETS，因此必须挂在该任务之后
tasks.configureEach {
    if (name == "copyFlutterAssetsRelease" || name == "mergeReleaseAssets") {
        doLast {
            outputs.files.forEach { outDir ->
                if (outDir.isDirectory) {
                    val mermaidDir = outDir.resolve("flutter_assets/assets/mermaid")
                    if (mermaidDir.exists()) mermaidDir.deleteRecursively()
                    val trayIcon = outDir.resolve("flutter_assets/assets/icons/tray.png")
                    if (trayIcon.exists()) trayIcon.delete()
                }
            }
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
