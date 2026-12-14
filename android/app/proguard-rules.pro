# DsPlayer R8 规则（docs/infra/APK-SIZE-20MB.md §4.3 微优化）
# Dart AOT 走 libapp.so，不经过 R8；此处仅覆盖 Android 宿主层（插件 Java/Kotlin + JNI 入口）。

# media_kit 系：native 层（libmediakitandroidhelper.so / libmedia_kit_native_event_loop.so，
# 本体打包剔除、由 MPV 插件 APK 提供）会按类名 JNI 回调 Java 侧；保守保留防止插件路径回退时断链。
-keep class com.alexmercerind.mediakit.** { *; }
-keep class com.alexmercerind.mediakit_native_event_loop.** { *; }

# audio_service（docs/music/MUSIC-PLAYER-DESIGN.md §八）：媒体通知/媒体会话/
# 控制栏全链。fork 无 consumer proguard 规则，R8 改名+裁剪后 release 实锤
# 媒体会话不建立、媒体通知不发布（仅 release 暴露，debug 不混淆正常）。
# 图标资源另见 res/raw/keep.xml（getIdentifier 字符串引用，shrinkResources 误删）。
-keep class com.ryanheise.audioservice.** { *; }

# LibRtmp 拉流客户端（io.antmedia:rtmp-client，RtmpDataSource 经 native JNI
# 按类名注册）：R8 改名会断 JNI 绑定，整包 keep
-keep class io.antmedia.rtmp_client.** { *; }

# Flutter 插件注册表通过反射创建插件（AGP 自带 rules 之外兜底）
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.plugins.** { *; }

# 桥接式内核插件（docs/player/BRIDGE-KERNEL-DESIGN.md）：IKernelBridge/
# IKernelEventSink 是本体↔插件 dex 的跨包契约接口，插件 stub 按原名
# implements。R8 混淆改名后插件 PathClassLoader 委派 parent 找不到原名，
# 会在插件 dex 内自载 stub 接口 → 与本体的接口成为两个 Class →
# `as IKernelBridge` 抛 ClassCastException（荣耀 release 实锤；debug 不混淆
# 无此问题）。必须保留原名。
-keep class com.dsplayer.ds_player.kernel_bridge.** { *; }

# FongMi media3 fork 的 ffmpeg 软解（plugin_ffmpeg）：DefaultRenderersFactory 经
# Class.forName 反射挂载 FfmpegVideo/AudioRenderer，代码无静态引用——R8 缺 keep
# 会整类删除 → release 静默回落 MediaCodec（仅 release 暴露，debug 不混淆）。
-keep class androidx.media3.decoder.ffmpeg.** { *; }

# media_kit / video_player 事件通过 Platform Channel 直连，无需额外规则；
# flutter_inappwebview 自带 consumer rules（AGP 自动合并）。

# FongMi fork 的 media3-datasource 带 Smb* 数据源类（SMB 播放栈，依赖已被
# configurations.all exclude 断掉）：R8 解析 datasource 类图时对其 smbj 引用
# 缺类，-dontwarn 豁免——运行期不走 smb:// scheme 永不触达，DsPlayer 无 SMB 源。
-dontwarn com.hierynomus.**

# km fork：jar 爬虫（csp_*）在运行期由 DexClassLoader 加载，按原名引用本体的 CatVod 契约类和
# OkHttp/Gson（R8 看不到这些调用）——改名或裁剪都会让 jar 里的类找不到父类/方法。
-keep class com.github.catvod.crawler.** { *; }
-keep class okhttp3.** { *; }
-keep class okio.** { *; }
-keep class com.google.gson.** { *; }
-dontwarn okhttp3.**
-dontwarn okio.**
-keepattributes Signature,*Annotation*
