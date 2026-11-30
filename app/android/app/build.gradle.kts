plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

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
        //  · CURL 关——Android 的 TLS 后端未定（Schannel 是 Windows 的），
        //    在那之前下载/在线曲源走 §16.6 的降级分支。
        externalNativeBuild {
            cmake {
                arguments += listOf(
                    "-DYINXIA_BUILD_TESTS=OFF",
                    "-DYINXIA_BUILD_CLI=OFF",
                    "-DYINXIA_WITH_CURL=OFF",
                )
            }
        }
        ndk {
            // 真机 arm64，armeabi-v7a 覆盖老设备，x86_64 给模拟器。
            abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64")
        }
    }

    externalNativeBuild {
        cmake {
            path = file("../../../CMakeLists.txt")
            // 根 CMakeLists 要 3.24+，SDK 缺省给的 3.22.1 不够。
            version = "3.31.6"
        }
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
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
