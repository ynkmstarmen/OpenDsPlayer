package com.dsplayer.ds_player.kernel_bridge

import android.content.Context
import com.dsplayer.ds_player.PluginTrust

/**
 * FFmpeg 软解 so 跨包加载器（plugin_ffmpeg 载体包，com.dsplayer.plugin.ffmpeg）。
 *
 * FongMi fork 的 media3-decoder-ffmpeg 仅 classes 进本体 dex，8 个 so 由本加载器
 * 按依赖序 System.load 插件 nativeLibraryDir 下的文件——先 ffmpeg 基础库再
 * libffmpegJNI（其 DT_NEEDED 依赖前序已加载的库）。成功后
 * androidx.media3.decoder.ffmpeg.FfmpegLibrary.isAvailable() 为 true，
 * DefaultRenderersFactory 反射挂载的 FfmpegAudio/VideoRenderer 自动生效；
 * 插件未装或加载失败则返回 false，Exo 回落官方 MediaCodec 解码路径。
 */
object FfmpegDecoderLoader {
    private const val PLUGIN_PKG = "com.dsplayer.plugin.ffmpeg"

    /** 加载顺序：C++ 运行时最先（真机实锤：FongMi so 动态依赖 libc++_shared，
     * 漏它 dlopen 直接 UnsatisfiedLinkError），avutil 为依赖根，libffmpegJNI 最后。 */
    private val LIBS = listOf(
        "libc++_shared.so",
        "libavutil.so",
        "libswresample.so",
        "libswscale.so",
        "libavcodec.so",
        "libavformat.so",
        "libavfilter.so",
        "libavdevice.so",
        "libffmpegJNI.so",
    )

    @Volatile
    private var loaded = false

    /** 幂等；失败不缓存（插件后装场景下次调用即可重试）。
     *
     * **签名校验（2026-10-22 外部报告 §1）**：包名存在不等于可信——恶意
     * 同包名 APK 的 so 会被 System.load 链进本进程。校验不通过直接返回 false
     * （等同「没装插件」，Exo 回落 MediaCodec），不抛异常打断播放。
     */
    @Synchronized
    fun ensureLoaded(context: Context): Boolean {
        if (loaded) return true
        // km fork：本体内置的 so（KmModules 解到 files/plugins/ffmpeg，本应用私有目录，
        // 不经 PluginTrust）优先；没有再走插件 APK
        val own = java.io.File(context.filesDir, "plugins/ffmpeg")
        if (java.io.File(own, "libffmpegJNI.so").exists()) {
            try {
                for (name in LIBS) System.load("${own.absolutePath}/$name")
                loaded = true
                android.util.Log.i("DSDEBUG-NATIVE", "ffmpeg decoder so loaded from bundled $own")
                return true
            } catch (e: Throwable) {
                android.util.Log.w("DSDEBUG-NATIVE", "bundled ffmpeg load failed: $e")
            }
        }
        val dir = try {
            @Suppress("DEPRECATION")
            context.packageManager.getPackageInfo(PLUGIN_PKG, 0)
                .applicationInfo?.nativeLibraryDir
        } catch (_: Exception) {
            null
        } ?: return false
        if (!PluginTrust.isTrusted(context, PLUGIN_PKG)) {
            android.util.Log.w(
                "DSDEBUG-NATIVE",
                "ffmpeg decoder 插件签名不可信，拒绝加载（$PLUGIN_PKG）",
            )
            return false
        }
        return try {
            for (name in LIBS) System.load("$dir/$name")
            loaded = true
            android.util.Log.i("DSDEBUG-NATIVE", "ffmpeg decoder so loaded from $dir")
            true
        } catch (e: Throwable) {
            // UnsatisfiedLinkError 是 Error 不是 Exception，必须 Throwable 兜
            android.util.Log.w("DSDEBUG-NATIVE", "ffmpeg decoder load failed: $e")
            false
        }
    }
}
