import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// 正式版的簽章金鑰。金鑰和密碼都不放進版本控制：`android/key.properties`
// （已經在 .gitignore 裡）寫著金鑰檔的位置和密碼，格式見 `android/key.properties.example`。
// 這個檔案不存在時（例如剛把專案抓下來）正式版會建置失敗，開發版不受影響。
// 不能安靜地改用開發用的金鑰：那樣建出來的裝得起來，但不能更新用正式金鑰簽的版本，
// 而且開發用金鑰的密碼是公開的，拿去發佈的話任何人都能做出蓋得過它的安裝檔。
val keyProperties = Properties().apply {
    val file = rootProject.file("key.properties")
    // 用 UTF-8 讀：預設的讀法遇到中文（例如路徑裡的字）會變成亂碼。
    if (file.exists()) file.reader(Charsets.UTF_8).use { load(it) }
}
val hasReleaseKey = keyProperties.getProperty("storeFile") != null

// 沒有正式金鑰、只想在自己的手機上試正式版時，明確地說要用開發用的金鑰：
//   flutter build apk --release -P allowDebugSigning=true
val allowDebugSigning = providers.gradleProperty("allowDebugSigning").orNull == "true"

android {
    namespace = "tw.com.tutorarthur.camboard.client"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "tw.com.tutorarthur.camboard.client"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKey) {
            create("release") {
                storeFile = file(keyProperties.getProperty("storeFile"))
                storePassword = keyProperties.getProperty("storePassword")
                keyAlias = keyProperties.getProperty("keyAlias")
                keyPassword = keyProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (hasReleaseKey) "release" else "debug")
        }
    }
}

// 知道這次要建什麼之後、開始建之前就檢查，不用等編譯完才失敗。
// 不能在上面讀設定的時候檢查：建開發版時也會讀到那一段。
gradle.taskGraph.whenReady {
    if (hasTask("${project.path}:preReleaseBuild") && !hasReleaseKey && !allowDebugSigning) {
        throw GradleException(
            "找不到正式版的簽章金鑰：請照 android/key.properties.example 建立 android/key.properties。" +
                "只是要自己試的話，加上 -P allowDebugSigning=true 用開發用的金鑰簽章，不能拿去發佈。",
        )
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
    // CameraControl.kt 要直接用到 WebRTC 的類別。flutter_webrtc 把它宣告成自己內部使用，
    // 所以這裡要再宣告一次才編譯得過；執行時用的仍然是 flutter_webrtc 帶進來的那一份。
    // 版本必須跟 flutter_webrtc 用的一致（1.6.3 用的是 150.7871.04），升級套件時要一起改。
    compileOnly("io.github.webrtc-sdk:android:150.7871.04")
}
