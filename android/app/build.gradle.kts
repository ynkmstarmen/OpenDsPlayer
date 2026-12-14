plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// FongMi fork 的 media3-datasource pom 挂了 SMB 播放栈（com.hierynomus:smbj →
// bcprov-jdk18on）：DsPlayer 无 SMB 源入口，整棵传递依赖是死重——PQC 参数资源
// 1.21MB（lowmcL1/L3/L5.bin.properties）+ dex 里 BouncyCastle 类合计 ~1.2MB
// （v0.7.0 体积 +1MB 的实锤根因，APK 分桶对比定案）。必须挂在 app 工程：Flutter
// 插件子工程（video_player_android）的 configurations.all 排除不传播到宿主解析树
// （实测出包资源仍在）。fork datasource 内 Smb* 类的缺类引用由 proguard
// -dontwarn 兜底，运行期不走 smb:// scheme 永不加载。
configurations.all {
    exclude(group = "com.hierynomus")
}


// DsPlayer Open 为 1.0.0 后继版：release 必须与已发布的 1.0.0（v1.0.0，用
// debug keystore 签名）**同签名**，否则老用户无法覆盖升级。故 release 恒用
// debug keystore（本地 ~/.android/debug.keystore，指纹 342f445d…f7b3），
// 不引入独立 release keystore——open 版无授权校验，签名无安全意义，维护
// 可覆盖升级优先。这样任何构建环境（有没有 key.properties）签名都一致。

android {
    namespace = "com.dsplayer.ds_player"
    compileSdk = 36

    // 不定义自定义 release signingConfig：release 一律用系统默认 debug
    // keystore 签名（见 buildTypes.release 的 signingConfig）。

    // 本体为 Exo-only：media_kit 的 mpv/ffmpeg native 库由「MPV 插件 APK」提供
    // （docs/plugin/PLUGIN-DESIGN.md），打包时剔除，本体省 ~15MB。
    // 例外：libmediakitandroidhelper.so 是 JNI 库（MediaKitAndroidHelper 静态块
    // System.loadLibrary），跨包 dlopen 无法向 JVM 注册 native 方法，必须随本体打包。
    packaging {
        jniLibs {
            // so 压缩存储（默认 extractNativeLibs=false 不压缩对齐，libflutter/
            // libapp 合计 ~19MB 原样占体积）；安装时系统解压，加载性能无可感知
            // 差异，分发体积近乎减半
            useLegacyPackaging = true
            excludes += setOf(
                "**/libmpv.so",
                "**/libavcodec.so",
                "**/libavformat.so",
                "**/libavutil.so",
                "**/libswscale.so",
                "**/libswresample.so",
                "**/libavfilter.so",
                "**/libavdevice.so",
                // FongMi fork 的 media3-decoder-ffmpeg 软解 JNI（classes 进 dex，8 个 so 由
                // plugin_ffmpeg 插件跨包 System.load 提供，未装插件自动回落官方解码路径）
                "**/libffmpegJNI.so",
                "**/libmedia_kit_native_event_loop.so",
                // drpy3 源运行时（hosts/fjs/APK接入指南.md §2 方式 A）：fjs 引擎
                // so 由「fjs 插件 APK」跨包 dlopen 提供（同 plugin_qjs 模式），
                // 本体仅保留 frb Dart 层（零 native 体积）。桌面 Windows 不走
                // 此剔除，fjs.dll 由 cargokit 正常编入 exe 目录。
                "**/libfjs.so",
            )
        }
    }
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // 身份 = 1.0.0 后继版（open）：包名与已发布的 1.0.0 一致，配合
        // v1.0.0 同款 debug keystore 签名 ⇒ 老用户可直接覆盖安装升级、数据保留。
        // namespace 保持 com.dsplayer.ds_player 不动（Kotlin 目录/插件桥同包名）。
        applicationId = "com.dsplayer.ds_player"
        // minSdk/targetSdk 显式钉死，不随 Flutter SDK 漂移（flutter.minSdkVersion=24）
        minSdk = 24
        // targetSdk 28：为「端内执行插件」（app 数据目录 dlopen/exec 下载的二进制/脚本引擎）
        // 保留能力——Android 10 (API 29) 起 W^X 限制按 targetSdk >= 29 生效，targetSdk 28
        // 在新系统上仍可 exec/dlopen 应用数据目录内的文件。
        // compileSdk 仍随插件生态要求保持 36（见 android/build.gradle.kts subprojects 补丁）。
        // 代价：非 Play 渠道分发无 35 门槛；新系统上大屏兼容模式（letterbox）。
        targetSdk = 28
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // 资源语言限定（docs/infra/APK-SIZE-20MB.md §4.3 微优化）
        resourceConfigurations += setOf("zh", "en")
    }

    buildTypes {
        debug {
            // debug 独立包名：与 release 数据隔离——flutter run/覆盖安装时
            // debug(versionCode 无 ABI 偏移) 对 release 拆分包是「降级」，
            // 会触发卸载清数据；隔离后互不影响
            applicationIdSuffix = ".debug"
        }
        release {
            // **恒用 debug keystore 签名**（与已发布的 1.0.0 v1.0.0 同款，
            // `signingConfigs.getByName("debug")`），任何构建环境签名一致
            // ⇒ 老用户从 1.0.0 覆盖升级不受签名阻碍。open 版无授权校验，
            // 不引入独立 release keystore（签名仅用于可覆盖升级一致性）。
            signingConfig = signingConfigs.getByName("debug")
            // R8 full + 资源收缩（docs/infra/APK-SIZE-20MB.md §4.3）
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    lint {
        // 非 Play 渠道分发（Releases 侧载），targetSdk 28 为端内插件执行能力
        // 预留（docs/plugin/PLUGIN-DESIGN.md §六），忽略 Play 的 targetSdk 过期检查
        disable += "ExpiredTargetSdkVersion"
    }

    // AGP 9 默认关闭 AIDL 编译：Python 爬虫插件桥的 IPySpiderService.aidl
    // 依赖它生成 Stub（docs/plugin/PY-PLUGIN-DESIGN.md §6.1）
    buildFeatures {
        aidl = true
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

// km fork：jar 爬虫（csp_*）普遍按原名用宿主的 OkHttp/Gson（与 StreamBox 宿主提供的集合一致）
dependencies {
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("com.google.code.gson:gson:2.11.0")
}
