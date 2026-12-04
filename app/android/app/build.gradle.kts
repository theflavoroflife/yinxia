import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// §18.10 release 签名的两条来路（见 android {} 里 signingConfigs 的注释）。
// 放在顶层：android {} 里 `java` 会被解析成 java 扩展，java.util 点不出来。
val keyProps = Properties().apply {
    val f = rootProject.file("key.properties")
    if (f.exists()) f.inputStream().use { load(it) }
}
fun signing(prop: String, env: String): String? =
    keyProps.getProperty(prop) ?: System.getenv(env)?.takeIf { it.isNotEmpty() }

android {
    // design.md §18.5：只改 applicationId 不改 namespace——Manifest 里
    // .MainActivity 按 namespace 相对解析，Kotlin 源码在 com.yinxia.yinxia 包下。
    namespace = "com.yinxia.yinxia"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // §18.5：applicationId 定为 com.yinxia.app（§8.1 的数据目录
        // /data/data/com.yinxia.app/files 跟着它走）。
        applicationId = "com.yinxia.app"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // §18.5：核心库不单独维护 Android 那份 CMake，指向仓库根的
        // CMakeLists.txt（core/ 只是它的子目录，没有自己的 project()）。
        // 产物 libyinxia_core.so 由 externalNativeBuild 打进 APK。
        //  · TESTS 关——Catch2 走 FetchContent，测试二进制也进不了 APK；
        //  · CLI 关——yinxia-convert 不随 Android 分发（FR-3.11）；
        //  · CURL 开——TLS 后端是 vendored Mbed TLS（§18.9，Windows 才是
        //    Schannel），下载/在线曲源和桌面同一套。
        externalNativeBuild {
            cmake {
                arguments += listOf(
                    "-DYINXIA_BUILD_TESTS=OFF",
                    "-DYINXIA_BUILD_CLI=OFF",
                    "-DYINXIA_WITH_CURL=ON",
                )
            }
        }
        ndk {
            // 真机 arm64，armeabi-v7a 覆盖老设备，x86_64 给模拟器。
            // `flutter build apk --split-per-abi`（CI，§18.10）走 AGP 的
            // splits.abi，和这里的 abiFilters 同时出现 AGP 直接报冲突，
            // 那时 ABI 由 splits 管。
            if (!project.hasProperty("split-per-abi")) {
                abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64")
            }
        }
    }

    externalNativeBuild {
        cmake {
            path = file("../../../CMakeLists.txt")
            // 根 CMakeLists 要 3.24+，SDK 缺省给的 3.22.1 不够。
            version = "3.31.6"
        }
    }

    // §18.10 release 签名：密钥不入库。两条来路，先到先用——
    //  · android/key.properties（本机，.gitignore 已挡）：storeFile /
    //    storePassword / keyAlias / keyPassword 四项，storeFile 相对 android/；
    //  · 环境变量 YINXIA_KEYSTORE / YINXIA_KEYSTORE_PASSWORD /
    //    YINXIA_KEY_ALIAS / YINXIA_KEY_PASSWORD（CI 从 secrets 解出来）。
    // 都没有就退回 debug 签名，`flutter build apk --release` 照样出包能装，
    // 只是不能拿去覆盖装正式签名的版本。
    val releaseStore = signing("storeFile", "YINXIA_KEYSTORE")

    signingConfigs {
        if (releaseStore != null) {
            create("release") {
                storeFile = rootProject.file(releaseStore)
                storePassword = signing("storePassword", "YINXIA_KEYSTORE_PASSWORD")
                keyAlias = signing("keyAlias", "YINXIA_KEY_ALIAS")
                keyPassword = signing("keyPassword", "YINXIA_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (releaseStore != null) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    // design.md §19.6：Android 上 Google Drive 的授权走 Google Play 服务的
    // AuthorizationClient（GoogleAuthBridge.kt）。
    implementation("com.google.android.gms:play-services-auth:22.0.0")
}

flutter {
    source = "../.."
}
