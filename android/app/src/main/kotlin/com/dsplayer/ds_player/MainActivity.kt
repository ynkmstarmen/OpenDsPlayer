package com.dsplayer.ds_player

import android.app.ActivityManager
import android.app.DownloadManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PictureInPictureParams
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import android.view.KeyEvent
import android.os.Build
import android.os.Process
import android.view.WindowManager
import android.util.Rational
import android.Manifest
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors
import java.util.concurrent.ThreadPoolExecutor
import com.ryanheise.audioservice.AudioServiceActivity
import com.dsplayer.ds_player.qjs.QjsEngineBridge
import com.dsplayer.ds_player.kernel_bridge.FfmpegDecoderLoader
import com.dsplayer.ds_player.kernel_bridge.KernelBridgeHost

// AudioServiceActivity（docs/music/MUSIC-PLAYER-DESIGN.md §八）：音乐前台服务/
// MediaSession 生命周期宿主基类（audio_service 要求，功能等同 FlutterActivity）
class MainActivity : AudioServiceActivity() {
    private var engineRef: FlutterEngine? = null

    /** 下载入队等待存储权限的结果（Android 9 及以下需要 WRITE） */
    private class PendingDownload(
        val args: Map<*, *>,
        val result: MethodChannel.Result,
    )

    private var pendingDownload: PendingDownload? = null

    /**
     * 首页浏览器下载入队（HOME-BROWSER-DESIGN §8.3）。
     *
     * Android 10+ 走系统 DownloadManager 不需要写存储权限；9 及以下
     * （targetSdk 28 的 legacy 路径）先申请 WRITE_EXTERNAL_STORAGE。
     */
    private fun enqueueBrowserDownload(args: Map<*, *>, result: MethodChannel.Result) {
        val url = args["url"]?.toString()?.trim().orEmpty()
        if (url.isEmpty() || !(url.startsWith("http://") || url.startsWith("https://"))) {
            result.error("bad_args", "下载地址无效", null)
            return
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q &&
            checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            if (pendingDownload != null) {
                result.error("busy", "正在等待存储权限", null)
                return
            }
            pendingDownload = PendingDownload(args, result)
            requestPermissions(
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                REQ_DOWNLOAD_STORAGE,
            )
            return
        }
        doEnqueueDownload(args, result)
    }

    private fun doEnqueueDownload(args: Map<*, *>, result: MethodChannel.Result) {
        val url = args["url"]?.toString()?.trim().orEmpty()
        val rawName = args["fileName"]?.toString().orEmpty()
        val fileName = sanitizeDownloadName(rawName)
        val title = args["title"]?.toString()?.takeIf { it.isNotBlank() } ?: fileName
        val mime = args["mimeType"]?.toString()?.takeIf { it.isNotBlank() }
        val ua = args["userAgent"]?.toString()?.takeIf { it.isNotBlank() }
        try {
            val request = DownloadManager.Request(Uri.parse(url)).apply {
                setTitle(title)
                setDescription("DsPlayer 浏览器下载")
                setNotificationVisibility(
                    DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED,
                )
                setDestinationInExternalPublicDir(
                    "${Environment.DIRECTORY_DOWNLOADS}/DsPlayer",
                    fileName,
                )
                setAllowedOverMetered(true)
                setAllowedOverRoaming(true)
                if (ua != null) addRequestHeader("User-Agent", ua)
                if (mime != null) setMimeType(mime)
            }
            val dm = getSystemService(DOWNLOAD_SERVICE) as DownloadManager
            dm.enqueue(request)
            result.success("已加入下载：$fileName")
        } catch (e: Exception) {
            result.error("enqueue_failed", e.message ?: "下载入队失败", null)
        }
    }

    /** DownloadManager 文件名限制：去路径分隔符/控制字符，兜底 download；
     *  全点文件名（'.'/'..'）会被解析成当前/父目录，必须拒绝 */
    private fun sanitizeDownloadName(name: String): String {
        val cleaned = name
            .replace(Regex("[\\\\/:*?\"<>|\\x00-\\x1F]"), "_")
            .replace(Regex("\\s+"), " ")
            .trim()
        if (cleaned.isEmpty() || Regex("^\\.+$").matches(cleaned)) {
            return "download"
        }
        return if (cleaned.length <= 120) cleaned else cleaned.substring(0, 120)
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        // Web 多开窗口「关窗回主窗口」的路由目标（WebWindowActivity.closeToMain）
        WebWindowActivity.mainTaskId = taskId
        // 挖孔区绘制双保险（Manifest 属性之外显式声明）：横屏沉浸（状态栏
        // 隐藏）时 DEFAULT cutout 模式挖孔区不渲染=黑条（真机实锤），
        // shortEdges 让内容延伸进挖孔区（docs/ui/TV-KEYBOARD-PUSH-DESIGN.md）
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
        ensureMusicNotificationChannel()
    }

    /**
     * 媒体通知渠道预占坑（锁屏显示修复，2026-09-30 大佬反馈实锤）：
     * audio_service fork 创建渠道写死 IMPORTANCE_LOW 且不设 lockscreenVisibility
     * （AudioService.java:691）——LOW 渠道部分 ROM 锁屏不显示、PRIVATE 默认
     * 锁屏隐藏内容。渠道属性在 O+ 固化（同 ID 重建不更新属性），故：
     * ①换新 ID com.dsplayer.music.v2 并在此预创建 IMPORTANCE_DEFAULT +
     *   VISIBILITY_PUBLIC；audio_service 侧 getNotificationChannel 非空即
     *   跳过创建（AudioService.java:689），属性保持 ours，零 fork 改动；
     * ②删除旧 com.dsplayer.music 渠道（固化的 LOW+PRIVATE 无法代码更新）。
     * Dart 侧 config（main.dart）的 androidNotificationChannelId 与此同步。
     */
    private fun ensureMusicNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            val manager = getSystemService(NotificationManager::class.java) ?: return
            val channel = NotificationChannel(
                MUSIC_NOTIFICATION_CHANNEL_ID,
                "音乐播放",
                NotificationManager.IMPORTANCE_DEFAULT,
            )
            channel.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC)
            channel.setDescription("音乐播放控制")
            manager.createNotificationChannel(channel)
            // 旧渠道（固化的 LOW+PRIVATE）清理；已删除渠道 delete 为 no-op
            manager.deleteNotificationChannel("com.dsplayer.music")
        } catch (_: Exception) {
            // 渠道准备失败不阻塞启动：audio_service 会按 config 兜底自建
        }
    }

    // QJS 引擎进程隔离桥（docs/plugin/QJS-PROCESS-ISOLATION-DESIGN.md §3.1）
    private val qjsEngineBridge by lazy { QjsEngineBridge(applicationContext) }

    companion object {
        // 媒体通知渠道 ID（ensureMusicNotificationChannel 预占坑；与 main.dart
        // AudioServiceConfig.androidNotificationChannelId 双处同步，勿只改一处）
        const val MUSIC_NOTIFICATION_CHANNEL_ID = "com.dsplayer.music.v2"

        // 首页浏览器下载：Android 9 及以下的 WRITE_EXTERNAL_STORAGE 请求码
        private const val REQ_DOWNLOAD_STORAGE = 0xD5

        // 图片原生下载池（进程级常驻，docs/infra/IMAGE-PY-PERF-DEV-PLAN.md T5）：
        // 池尺寸防线程创建抖动，并发与池尺寸统一经 setImageWorkers 热调整
        // （docs/ui/VOD-PERF-OPT-DESIGN.md P0-3：Dart 侧并发 = imageWorkers，
        // 不再锁死 6）
        private val imagePool: ThreadPoolExecutor =
            Executors.newFixedThreadPool(16) as ThreadPoolExecutor

        // 在途连接注册表（P0-2 分段可取消）：id → 连接，cancelImage 时
        // disconnect 让阻塞中的 read 立即抛异常释放槽位
        private val activeConns =
            java.util.concurrent.ConcurrentHashMap<String, HttpURLConnection>()
        private val cancelledIds: MutableSet<String> =
            java.util.concurrent.ConcurrentHashMap.newKeySet()
    }

    override fun onResume() {
        super.onResume()
        // 回前台强制收后台岛（IslandOverlay 悬浮窗兜底收起，防与前台岛叠影）
        IslandOverlay.forceHideIfShowing()
        // 智能安装转发（2026-10-14）：ImportGate 经进程内静态通道塞的
        // aiScan payload（主任务被 moveTaskToFront 拉回的场景没有新
        // intent，onResume 是唯一触发点）；Dart 未就绪时暂存 pendingIncoming
        PyPluginBridge.dispatchPendingAiScan()
    }

    override fun onDestroy() {
        // 插件/服务进程统一清算（PluginShutdown 单点，按进程形态全量覆盖，
        // 不按插件点名；新增进程形态插件自动被覆盖）。判定用
        // !isChangingConfigurations 而非 isFinishing（2026-09-29 小米真机
        // 实锤缺口）：划卡移除任务/系统回收 Activity 时 isFinishing=false
        // 但任务确实没了——宿主进程 cached 存活带着 py 插件 bind 常驻跑
        // 旧实例；isChangingConfigurations 仅旋转/深色切换等重建场景为
        // true（插件继续服务，不杀）
        if (!isChangingConfigurations) {
            PluginShutdown.shutdownAll(this)
        }
        super.onDestroy()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        // 热启动：外部打开 py 文件（MT 管理器/QQ 分享「用 DsPlayer 打开」）
        PyPluginBridge.handleIncomingIntent(intent)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == PyPluginBridge.REQ_STORAGE) {
            PyPluginBridge.onPermissionResult(
                grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED)
        }
        if (requestCode == REQ_DOWNLOAD_STORAGE) {
            val pending = pendingDownload
            pendingDownload = null
            if (pending == null) return
            if (grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                doEnqueueDownload(pending.args, pending.result)
            } else {
                pending.result.error("permission", "未授予存储权限，无法保存到下载目录", null)
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        // SAF 文件夹授权（兼容模式）结果：持久化 tree grant 并回 Dart
        if (requestCode == PathPickerBridge.REQ_TREE) {
            PathPickerBridge.onTreeResult(if (resultCode == RESULT_OK) data?.data else null)
        }
        // SAF 文件选择（通用文件/目录选择桥）结果：兜底解析后回 uri 字符串
        if (requestCode == PathPickerBridge.REQ_DOC) {
            PathPickerBridge.onDocResult(if (resultCode == RESULT_OK) data?.data else null)
        }
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        // PiP 模式感知（docs/player/PLAYER-FIX-BATCH4-DESIGN.md §一）：Dart 侧
        // 收到 true 推纯黑覆盖路由（只渲染播放视图），false 弹出
        engineRef?.dartExecutor?.binaryMessenger?.let {
            MethodChannel(it, "com.dsplayer/pip").invokeMethod(
                "pipModeChanged", isInPictureInPictureMode)
        }
    }

    /**
     * 前台服务启动（background/service_host 两通道共用）：进程前台走
     * [startService]——无 FGS 5s 内必须 startForeground 的系统契约，规避
     * MIUI 后台管控/进程冻结延迟调度 onStartCommand 时主进程被
     * ForegroundServiceDidNotStartInTimeException 直接杀掉（2026-09-22
     * 真机 crash buffer 实锤，BackgroundPlayService）。进程后台只能保留
     * startForegroundService（后台 startService 在 O+ 抛
     * IllegalStateException，由调用方 catch）。
     */
    private fun startFgs(intent: Intent) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            startService(intent)
            return
        }
        val am = getSystemService(ACTIVITY_SERVICE) as ActivityManager
        val foreground = am.runningAppProcesses?.any {
            it.pid == Process.myPid() &&
                it.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
        } == true
        if (foreground) startService(intent) else startForegroundService(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        engineRef = flutterEngine
        // QJS 引擎进程隔离桥（docs/plugin/QJS-PROCESS-ISOLATION-DESIGN.md §3.1）：
        // 主进程 ↔ :qjs 子进程（bindService + AIDL + DeathRecipient）
        qjsEngineBridge.attach(flutterEngine.dartExecutor.binaryMessenger)
        // Python 爬虫插件桥（docs/plugin/PY-PLUGIN-DESIGN.md §6.1）：探测/权限/绑定/AIDL 转发
        PyPluginBridge.register(this, flutterEngine.dartExecutor.binaryMessenger)
        // 通用文件/目录选择桥（services/path_picker.dart）：SAF 选择器 + 厂商兼容
        PathPickerBridge.register(this, flutterEngine.dartExecutor.binaryMessenger)
        // km fork：TVBox jar（csp_*）爬虫宿主（lib/km/km_jar.dart ↔ MethodChannel km/jar）
        com.dsplayer.ds_player.km.KmJarBridge.register(this, flutterEngine.dartExecutor.binaryMessenger)
        // 桥接式内核插件宿主（docs/player/BRIDGE-KERNEL-DESIGN.md）：
        // DexClassLoader 加载插件桥类（IJK 等 Java 层播放器内核），SurfaceProducer 出帧
        KernelBridgeHost.register(
            this,
            flutterEngine.dartExecutor.binaryMessenger,
            flutterEngine,
        )
        // 外部「用 DsPlayer 打开」py 文件（冷启动 intent 也在 Flutter 就绪后补处理）
        PyPluginBridge.handleIncomingIntent(intent)
        // Debug 自动化通道：adb 广播语义指令驱动 app。
        //
        // ## 安全边界（2026-10-21 外部评估 P0 修复，已实测打穿后加固）
        // 原实现：release 同样无条件注册、无发送方校验、注册不带权限——
        // targetSdk 28 下两参数 registerReceiver 默认 exported，**设备上任何
        // 已安装应用**都能发这条广播执行调试 CLI。实测在 2.1.1 release 包上
        // sandbox（宿主 shell 直通）/ factoryreset / agent_cfg 全部成功执行。
        //
        // 现在两层防护，缺一不可：
        // ① **发送方同签名校验**（本处）：只接受与本包同一证书签名的发送方。
        //    挡住「任意第三方 App 投递」；adb 广播的 sendingUid 是 shell/root，
        //    签名不同 → 拒绝。
        // ② **动作白名单**（Dart 侧 `DebugAutomation._releaseAllowed`）：
        //    release 只放行只读诊断动作。挡住「本签名包 / 未来新增动作」越权。
        //
        // 保留注册的原因：MCP / Agent / 真机自动化验收依赖这条通道；debug 包
        // 需要完整能力。故不整体删除，而是按上述两层收口。
        val debugReceiver = object : android.content.BroadcastReceiver() {
            override fun onReceive(context: android.content.Context, intent: android.content.Intent) {
                engineRef?.dartExecutor?.binaryMessenger?.let {
                    MethodChannel(it, "com.dsplayer/debug").invokeMethod(
                        "cmd",
                        mapOf(
                            "action" to intent.getStringExtra("action"),
                            "arg" to intent.getStringExtra("arg"),
                        ),
                    )
                }
            }
        }
        val debugFilter = android.content.IntentFilter("com.dsplayer.DEBUG")
        // 发送方准入（2026-10-21 外部实测报告 F-01/F-02 修复）：
        // - release：带 **signature 级权限** 注册（四参）。系统在投递前校验
        //   发送方是否持有该权限 ⇒ 第三方应用与 adb（shell）**根本投不进来**，
        //   不需要在 onReceive 里做事后判断。
        //   （原先用 Binder.getCallingUid() 做同签名校验：receiver 由主线程
        //   派发，此时无活跃 Binder 事务，getCallingUid() 返回本进程 UID ⇒
        //   恒真，等于没做。已由外部报告证伪并实测复现。）
        // - debug：明文注册，保留 adb 自动化与被测能力（开发/验收流程依赖）。
        val isDebuggable =
            (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0
        // ⚠️ signature 级权限的声明者是「首个安装的包」，debug 与 release
        // 是两个 applicationId（.debug 后缀）但同签名——两边若声明同一个
        // 权限名，第二个包会 INSTALL_FAILED_DUPLICATE_PERMISSION（实测）。
        // 故**按实际包名派生权限名**：release = ...DEBUG_BUS，
        // debug = ...DEBUG_BUS.debug，各自独立、互不干扰。
        run {
            val perm = "$packageName.permission.DEBUG_BUS"
            if (isDebuggable) {
                registerReceiver(debugReceiver, debugFilter)
            } else {
                registerReceiver(debugReceiver, debugFilter, perm, null)
            }
        }
        // PDF 预览桥（TEXT-PREVIEW-ACTION-DESIGN §五）：PdfRenderer 按页渲 PNG
        PdfBridge.register(flutterEngine.dartExecutor.binaryMessenger)
        // 首页浏览器下载（HOME-BROWSER-DESIGN §8.3）：系统 DownloadManager
        // 入队，通知栏进度/完成后点按打开都由系统提供
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.dsplayer/download",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "enqueue" -> enqueueBrowserDownload(
                    call.arguments as? Map<*, *> ?: emptyMap<Any, Any>(),
                    result,
                )
                else -> result.notImplemented()
            }
        }
        // 图片原生下载：部分图床（如豆瓣）按 TLS 指纹风控，dart:io 带
        // 正确 Referer/UA 仍 403，原生 HttpURLConnection 可过。仅 Android 用。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/image")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "fetchImage" -> {
                        val url = call.argument<String>("url") ?: ""
                        val headers =
                            call.argument<Map<String, String>>("headers") ?: emptyMap()
                        // 取消通道 id：空串 = 无取消（漫画预取等）；非空注册进
                        // activeConns，body 读取循环同步检查 cancelledIds
                        val id = call.argument<String>("id") ?: ""
                        imagePool.execute {
                            var bytes: ByteArray? = null
                            // 错误码透传（P0-3 毒化决策）：0=成功，-1=网络异常
                            // （超时/断网），-2=被取消，else=HTTP 状态码
                            var errCode = 0
                            try {
                                val conn = URL(url).openConnection() as HttpURLConnection
                                headers.forEach { (k, v) -> conn.setRequestProperty(k, v) }
                                conn.connectTimeout = 15000
                                conn.readTimeout = 15000
                                val code = conn.responseCode
                                if (id.isNotEmpty() && cancelledIds.remove(id)) {
                                    conn.disconnect()
                                    errCode = -2
                                } else if (code in 200..299) {
                                    if (id.isNotEmpty()) activeConns[id] = conn
                                    val out = java.io.ByteArrayOutputStream()
                                    conn.inputStream.use { ins ->
                                        val buf = ByteArray(64 * 1024)
                                        while (true) {
                                            if (id.isNotEmpty() && cancelledIds.remove(id)) {
                                                errCode = -2
                                                break
                                            }
                                            val n = ins.read(buf)
                                            if (n < 0) break
                                            out.write(buf, 0, n)
                                        }
                                    }
                                    if (errCode == 0) bytes = out.toByteArray()
                                } else {
                                    errCode = code
                                }
                            } catch (_: Exception) {
                                if (errCode == 0) errCode = -1
                            } finally {
                                if (id.isNotEmpty()) {
                                    activeConns.remove(id)
                                    cancelledIds.remove(id)
                                }
                            }
                            runOnUiThread {
                                if (bytes != null) result.success(bytes)
                                else result.error("DL_FAIL", errCode.toString(), null)
                            }
                        }
                    }
                    "cancelImage" -> {
                        // 离屏让位（P0-2）：标记 + disconnect（read 抛异常收尾）
                        val id = call.argument<String>("id") ?: ""
                        if (id.isNotEmpty()) {
                            cancelledIds.add(id)
                            activeConns[id]?.disconnect()
                        }
                        result.success(true)
                    }
                    "setImageWorkers" -> {
                        // 设置热切换：原生池尺寸跟随（Activity 销毁不 shutdown，进程级常驻）
                        val n = (call.argument<Int>("workers") ?: 16).coerceIn(1, 16)
                        imagePool.corePoolSize = n
                        imagePool.maximumPoolSize = n
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        // Web 源多开挂机窗口 v2（docs/web/WEB-WINDOW-DESIGN.md）：WebPane
        // 菜单「新窗口打开」→ 原生 WebView 独立任务栈（MULTIPLE_TASK 连开
        // 多张最近任务卡片）；ds.js/ext 脚本走进程内静态表（Intent extra
        // 有 1MB Binder 上限）；窗口 ds 桥信封经 WebWindowActivity 回程
        // 通道转发主引擎（DsBridge 全能力），结果/远端求值反向路由
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/webwin")
            .also { WebWindowActivity.attachChannel(it) }
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "open" -> {
                        val url = call.argument<String>("url") ?: ""
                        val name = call.argument<String>("name") ?: "Web"
                        val ext = call.argument<String>("ext")
                        val ds = call.argument<String>("ds")
                        if (url.isEmpty()) {
                            result.error("NO_URL", "empty url", null)
                            return@setMethodCallHandler
                        }
                        if (WebWindowActivity.aliveCount >= WebWindowActivity.MAX_WINDOWS) {
                            result.success(mapOf("state" to "limit"))
                            return@setMethodCallHandler
                        }
                        val extId = ext?.takeIf { it.isNotBlank() }?.let { WebWindowActivity.putPayload(it) } ?: 0
                        val dsId = ds?.takeIf { it.isNotBlank() }?.let { WebWindowActivity.putPayload(it) } ?: 0
                        val winId = WebWindowActivity.allocWinId()
                        val i = Intent(this, WebWindowActivity::class.java)
                            .putExtra(WebWindowActivity.EXTRA_URL, url)
                            .putExtra(WebWindowActivity.EXTRA_NAME, name)
                            .putExtra(WebWindowActivity.EXTRA_EXT_ID, extId)
                            .putExtra(WebWindowActivity.EXTRA_DS_ID, dsId)
                            .putExtra(WebWindowActivity.EXTRA_WIN_ID, winId)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_MULTIPLE_TASK)
                        startActivity(i)
                        result.success(mapOf("state" to "ok", "winId" to winId))
                    }
                    "bridgeResult" -> {
                        // 信封结果 → 窗口页面 Promise resolve
                        val winId = call.argument<Int>("winId") ?: 0
                        val callId = call.argument<Int>("callId") ?: 0
                        val payload = call.argument<String>("result") ?: "{}"
                        WebWindowActivity.byWinId(winId)?.bridgeResult(callId, payload)
                        result.success(true)
                    }
                    "evalJs" -> {
                        // resolver 回查借道：窗口页面执行 JS（Promise-aware）
                        val winId = call.argument<Int>("winId") ?: 0
                        val evalId = call.argument<Int>("evalId") ?: 0
                        val js = call.argument<String>("js") ?: "null"
                        WebWindowActivity.byWinId(winId)?.evalJs(evalId, js)
                        result.success(true)
                    }
                    "winBack" -> {
                        (call.argument<Int>("winId") ?: 0)
                            .let { WebWindowActivity.byWinId(it) }?.goBack()
                        result.success(true)
                    }
                    "winToast" -> {
                        val winId = call.argument<Int>("winId") ?: 0
                        val msg = call.argument<String>("msg") ?: ""
                        WebWindowActivity.byWinId(winId)?.let { it.toast(msg) }
                        result.success(true)
                    }
                    "winExit" -> {
                        (call.argument<Int>("winId") ?: 0)
                            .let { WebWindowActivity.byWinId(it) }?.closeToMain()
                        result.success(true)
                    }
                    "focusMain" -> {
                        // openVod 后详情页已在主壳栈顶——拉主任务前台
                        // （PyPluginBridge.moveTaskToFront 同款，REORDER_TASKS）
                        try {
                            val am = getSystemService(ACTIVITY_SERVICE) as ActivityManager
                            am.moveTaskToFront(
                                this.taskId,
                                ActivityManager.MOVE_TASK_WITH_HOME,
                            )
                        } catch (_: Exception) {
                        }
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/kernel_plugin")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "dispatchKey" -> {
                        // 网页遥控器（GATEWAY-HOME-DESIGN §九）：局域网按键经
                        // 网关→Dart 通道合成【本窗口】KeyEvent——走引擎真实
                        // 按键流（HardwareKeyboard→Focus→Shortcuts），与实体
                        // 遥控器同一条通路；INJECT_EVENTS 不涉及（只进自己窗口）
                        val code = call.argument<Int>("code") ?: -1
                        if (code > 0) {
                            runOnUiThread {
                                dispatchKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code))
                                dispatchKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code))
                            }
                            result.success(true)
                        } else {
                            result.error("BAD_CODE", "code must be positive", null)
                        }
                    }
                    "deviceInfo" -> {
                        // 网关首页品牌条（GATEWAY-HOME-DESIGN §三）：设备型号
                        result.success(
                            mapOf(
                                "model" to android.os.Build.MODEL,
                                "manufacturer" to android.os.Build.MANUFACTURER,
                            )
                        )
                    }
                    "queryMediaAudio" -> {
                        // 音乐雷达 MediaStore 快路径（MY-MUSIC-UPGRADE-DESIGN
                        // §9.2A）：系统媒体库已索引各音乐 App 下载目录 + ID3
                        // 元数据现成（TITLE/ARTIST/DURATION 直接入轨）；查询
                        // 条件 IS_MUSIC=1、时长≥30s、大小≥300KB（滤铃声/
                        // 提示音/截断缓存）。毫秒级完成，零 IO 风暴
                        try {
                            val out = mutableListOf<Map<String, Any>>()
                            val proj = arrayOf(
                                MediaStore.Audio.Media.DATA,
                                MediaStore.Audio.Media.TITLE,
                                MediaStore.Audio.Media.ARTIST,
                                MediaStore.Audio.Media.DURATION,
                                MediaStore.Audio.Media.SIZE,
                            )
                            contentResolver.query(
                                MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                                proj,
                                "${MediaStore.Audio.Media.IS_MUSIC}!=0 AND " +
                                    "${MediaStore.Audio.Media.DURATION}>=30000 AND " +
                                    "${MediaStore.Audio.Media.SIZE}>=307200",
                                null, null,
                            )?.use { c ->
                                while (c.moveToNext()) {
                                    val path = c.getString(0) ?: continue
                                    out.add(
                                        mapOf(
                                            "path" to path,
                                            "title" to (c.getString(1) ?: ""),
                                            "artist" to (c.getString(2) ?: ""),
                                            "durationMs" to c.getLong(3),
                                            "sizeBytes" to c.getLong(4),
                                        )
                                    )
                                }
                            }
                            result.success(out)
                        } catch (e: Exception) {
                            result.error("MEDIASTORE_FAIL", e.message, null)
                        }
                    }
                    "pluginTrustState" -> {
                        // 插件签名信任状态查询（2026-10-22）：UI 用它在插件卡片
                        // 上标「签名未信任」，并给出「信任并启用」出口。
                        // 返回 verdict 三态（ok/foreign/absent）+ 已装证书 +
                        // 是否已记录，调用方据此决定是否显示警告。
                        val pkg = call.argument<String>("package") ?: ""
                        val verdict = PluginTrust.verify(this, pkg)
                        result.success(
                            mapOf(
                                "verdict" to verdict.name.lowercase(),
                                "certs" to PluginTrust.installedCerts(this, pkg).toList(),
                                "recorded" to PluginTrust.recordedCerts(this, pkg).toList(),
                            )
                        )
                    }
                    "pluginTrustAccept" -> {
                        // 手动信任当前已装版本（APK 不是经本应用装的场景：文件
                        // 管理器直装 / 商店更新 / 自编译）。用户点「信任并启用」
                        // 才走到这里——显式授权语义，与装机时的 TOFU 等价。
                        val pkg = call.argument<String>("package") ?: ""
                        result.success(PluginTrust.recordInstalled(this, pkg))
                    }
                    "queryNativeLibDir" -> {
                        val pkg = call.argument<String>("package") ?: ""
                        // 校验的 so 名可指定：mpv 插件 libmpv.so（缺省）、
                        // QJS 插件 libquickjs_bridge.so（docs/plugin/QJS-PLUGIN-DESIGN.md §5.2）
                        val libName = call.argument<String>("lib") ?: "libmpv.so"
                        // 插件签名校验（2026-10-22 外部报告 §1）：本方法的返回值
                        // 直接决定 Dart 侧 dlopen 哪个 so。同包名冒充包在这里
                        // 若不拦，后面的 DynamicLibrary.open 就会把攻击者的 so
                        // 链进主进程。不可信 → 当作「没装」（null），与
                        // 「未安装」同路径（调用方已有回落/提示）。
                        //
                        // 日志区分两态（2026-10-22 真机实锤）：没装是**正常**
                        // 探测（插件中心会遍历全部 descriptor），打成 warn 级
                        // 「拒绝不可信」会让人以为出了问题。
                        val verdict = PluginTrust.verify(this, pkg)
                        if (verdict != PluginTrust.Verdict.OK) {
                            if (verdict == PluginTrust.Verdict.FOREIGN) {
                                android.util.Log.w(
                                    "DSDEBUG-NATIVE",
                                    "queryNativeLibDir 拒绝不可信插件：pkg=$pkg",
                                )
                            }
                            result.success(null)
                        } else try {
                            @Suppress("DEPRECATION")
                            val info = packageManager.getPackageInfo(pkg, 0)
                            val dir = info.applicationInfo?.nativeLibraryDir
                            val libFile = dir?.let { File(it, libName) }
                            android.util.Log.d(
                                "DSDEBUG-NATIVE",
                                "queryNativeLibDir pkg=$pkg lib=$libName dir=$dir " +
                                    "exists=${libFile?.exists()}",
                            )
                            if (libFile?.exists() == true) {
                                // 一次查询返回 libDir + versionName + 插件元数据
                                // （插件版本/内核版本双概念，docs/plugin/PY-PLUGIN-DESIGN.md）
                                val meta = PluginMetaReader.read(this, pkg)
                                result.success(
                                    mapOf(
                                        "libDir" to dir,
                                        "versionName" to info.versionName,
                                        "pluginVersion" to meta["pluginVersion"],
                                        "component" to meta["component"],
                                        "componentVersion" to meta["componentVersion"],
                                    )
                                )
                            } else {
                                result.success(null)
                            }
                        } catch (e: PackageManager.NameNotFoundException) {
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("QUERY_FAILED", e.message, null)
                        }
                    }
                    "loadFfmpegDecoder" -> {
                        // FFmpeg 软解 so 跨包加载（plugin_ffmpeg 载体包，FfmpegDecoderLoader）：
                        // 成功 → FfmpegLibrary.isAvailable()=true，fork media3 的
                        // DefaultRenderersFactory 自动挂 FfmpegAudio/VideoRenderer；
                        // 失败（未装插件/ABI 不符）→ false，Exo 回落官方 MediaCodec 路径
                        result.success(FfmpegDecoderLoader.ensureLoaded(this))
                    }
                    "queryApkSourceDir" -> {
                        // 资源型插件（plugin_agent 等，无 so 载体）探测：
                        // 按 sourceDir 存在判定，供宿主「当 zip 读 assets」固化用
                        val pkg = call.argument<String>("package") ?: ""
                        // 签名校验（2026-10-22 外部报告 §1）：固化会把插件 APK 的
                        // assets 拷进私有目录并被当作代码/模板消费，来源必须是
                        // 本项目的插件包。日志区分「没装」（正常探测）与
                        // 「装了但不可信」（真实风险），见 queryNativeLibDir 注释。
                        val verdict = PluginTrust.verify(this, pkg)
                        if (verdict != PluginTrust.Verdict.OK) {
                            if (verdict == PluginTrust.Verdict.FOREIGN) {
                                android.util.Log.w(
                                    "DSDEBUG-NATIVE",
                                    "queryApkSourceDir 拒绝不可信插件：pkg=$pkg",
                                )
                            }
                            result.success(null)
                        } else try {
                            @Suppress("DEPRECATION")
                            val info = packageManager.getPackageInfo(pkg, 0)
                            val src = info.applicationInfo?.sourceDir
                            if (src != null && File(src).exists()) {
                                val meta = PluginMetaReader.read(this, pkg)
                                result.success(
                                    mapOf(
                                        "sourceDir" to src,
                                        "versionName" to info.versionName,
                                        "pluginVersion" to meta["pluginVersion"],
                                        "component" to meta["component"],
                                        "componentVersion" to meta["componentVersion"],
                                        // 注入模板版本随固化透传（评审 P2-1）：meta
                                        // 整体替换落盘，漏带此字段会把包声明的
                                        // injectCompat 抹回缺省 1——未来升 v2 的
                                        // 包固化后静默错配
                                        "injectCompat" to meta["injectCompat"],
                                    )
                                )
                            } else {
                                result.success(null)
                            }
                        } catch (e: PackageManager.NameNotFoundException) {
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("QUERY_FAILED", e.message, null)
                        }
                    }
                    "isPackageInstalled" -> {
                        // 通用包探测（bundle 安装器横幅用，docs/plugin/PLUGIN-BUNDLE-DESIGN.md §五）
                        //
                        // ⚠️ 这是**通用**存在性探测，不是插件信任判定：IDM+ 等
                        // 外部 App 探测也走它（lib/services/idm_downloader.dart）。
                        // 2026-10-22 一度在这里加签名门，导致「1DM+ 明明装着却报
                        // 未安装」+ 三方插件在市场里恒显示未安装——已撤销。
                        // 插件信任一律在**加载路径**判（PluginTrust.isTrusted）。
                        val pkg = call.argument<String>("package") ?: ""
                        try {
                            @Suppress("DEPRECATION")
                            val info = packageManager.getPackageInfo(pkg, 0)
                            result.success(mapOf("installed" to true, "versionName" to info.versionName))
                        } catch (e: PackageManager.NameNotFoundException) {
                            result.success(mapOf("installed" to false, "versionName" to null))
                        } catch (e: Exception) {
                            result.error("QUERY_FAILED", e.message, null)
                        }
                    }
                    "launchMainActivity" -> {
                        // 拉起外部 app 主界面（bundle 安装器横幅用，约定目标包主
                        // activity 类名为 <pkg>.MainActivity，与各插件工程一致）
                        val pkg = call.argument<String>("package") ?: ""
                        try {
                            val i = Intent(Intent.ACTION_MAIN).setClassName(pkg, "$pkg.MainActivity")
                            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(i)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("LAUNCH_FAILED", e.message, null)
                        }
                    }
                    "uninstallPluginApk" -> {
                        // 一键转换的收尾：跳系统卸载确认页（app 无静默卸载权限，
                        // 用户点一次系统确认即移除插件 APK 与桌面图标）。
                        // 包名可指定（mpv 缺省；qjs 插件传 com.dsplayer.plugin.qjs）
                        val pluginPkg = call.argument<String>("package")
                            ?: "com.dsplayer.plugin.mpv"
                        try {
                            val i = Intent(
                                Intent.ACTION_DELETE,
                                android.net.Uri.parse("package:$pluginPkg")
                            )
                            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(i)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("UNINSTALL_FAILED", e.message, null)
                        }
                    }
                    "installApkFromCache" -> {
                        // 市场安装 APK 直装通道（docs/plugin/PLUGIN-MARKET-DESIGN.md
                        // §6.2）：cache 内 APK 经 FileProvider 拉起系统安装器
                        //（app 无静默安装面，用户在系统页点一次确认）
                        //
                        // **装机即记录信任（2026-10-22 三方插件生态前提）**：
                        // 在拉起系统安装器之前读这个 APK 文件的签名证书并记进
                        // PluginTrust（pkg → certs）。用户主动点「安装」就是一次
                        // 显式授权——三方作者用自己的 keystore 签的插件包装完
                        // 即可正常加载，零额外操作。没有这一步，插件劫持防护会把
                        // 所有非官方签名的插件（三方市场 / 二进制插件）全部拒掉。
                        val path = call.argument<String>("path") ?: ""
                        try {
                            val f = File(path)
                            if (!f.exists()) {
                                result.error("APK_NOT_FOUND", "下载文件不存在", null)
                            } else {
                                // 解析失败不阻断安装（老包/异常归档）：装完后
                                // 加载被拒时，插件中心仍可手动「信任并启用」
                                val trustedPkg = PluginTrust.recordFromApk(this, f.absolutePath)
                                android.util.Log.i(
                                    "plugin-trust",
                                    "install intent path=$path trustedPkg=$trustedPkg",
                                )
                                val uri = FileProvider.getUriForFile(
                                    this, "$packageName.apkprovider", f
                                )
                                val i = Intent(Intent.ACTION_VIEW)
                                    .setDataAndType(
                                        uri,
                                        "application/vnd.android.package-archive"
                                    )
                                    .addFlags(
                                        Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                            Intent.FLAG_ACTIVITY_NEW_TASK
                                    )
                                startActivity(i)
                                result.success(true)
                            }
                        } catch (e: Exception) {
                            result.error("INSTALL_FAILED", e.message, null)
                        }
                    }
                    "downloadViaIdm" -> {
                        // IDM+ 下载调起（docs/plugin/BATCH-20260917-DESIGN.md §一）：
                        // 优先 ACTION_VIEW 直指 UrlHandlerDownloader（1DM+ v18.2 反编译
                        // 实锤协议：extra_filename 定保存名、extra_referer/useragent/
                        // cookies 注入防盗链头，真机验证文件名生效）；组件缺失（免费
                        // 版/旧版）回落 ACTION_SEND 文本分享（文件名不可控）。包名由
                        // Dart 侧 isPackageInstalled 探测后传入
                        val pkg = call.argument<String>("package") ?: ""
                        val url = call.argument<String>("url") ?: ""
                        val filename = call.argument<String>("filename")
                        val headers = call.argument<HashMap<String, String>>("headers")
                        try {
                            if (pkg.isEmpty() || url.isEmpty()) {
                                throw IllegalArgumentException("package/url required")
                            }
                            try {
                                val v = Intent(Intent.ACTION_VIEW)
                                v.component = ComponentName(
                                    pkg, "idm.internet.download.manager.UrlHandlerDownloader"
                                )
                                v.data = android.net.Uri.parse(url)
                                filename?.takeIf { it.isNotEmpty() }?.let {
                                    v.putExtra("extra_filename", it)
                                }
                                headers?.forEach { (k, value) ->
                                    when (k.lowercase()) {
                                        "referer", "referrer" -> v.putExtra("extra_referer", value)
                                        "user-agent" -> v.putExtra("extra_useragent", value)
                                        "cookie" -> v.putExtra("extra_cookies", value)
                                    }
                                }
                                v.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                startActivity(v)
                            } catch (e: ActivityNotFoundException) {
                                val i = Intent(Intent.ACTION_SEND)
                                i.type = "text/plain"
                                i.setPackage(pkg)
                                i.putExtra(Intent.EXTRA_TEXT, url)
                                i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                startActivity(i)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("LAUNCH_FAILED", e.message, null)
                        }
                    }
                    "downloadViaIdmBatch" -> {
                        // IDM+ 批量下载调起（整剧逐集）：url_list +
                        // url_list.filename 一一对应（1DM+ 协议批量形态，
                        // 用户提供）；headers/组件回落策略同 downloadViaIdm
                        val pkg = call.argument<String>("package") ?: ""
                        val urls = call.argument<ArrayList<String>>("urls")
                        val names = call.argument<ArrayList<String>>("filenames")
                        val headers = call.argument<HashMap<String, String>>("headers")
                        try {
                            if (pkg.isEmpty() || urls.isNullOrEmpty()) {
                                throw IllegalArgumentException("package/urls required")
                            }
                            val list = ArrayList<String>(urls)
                            val nameList = names ?: ArrayList()
                            try {
                                val v = Intent(Intent.ACTION_VIEW)
                                v.component = ComponentName(
                                    pkg, "idm.internet.download.manager.UrlHandlerDownloader"
                                )
                                v.putStringArrayListExtra("url_list", list)
                                v.putStringArrayListExtra("url_list.filename", nameList)
                                headers?.forEach { (k, value) ->
                                    when (k.lowercase()) {
                                        "referer", "referrer" -> v.putExtra("extra_referer", value)
                                        "user-agent" -> v.putExtra("extra_useragent", value)
                                        "cookie" -> v.putExtra("extra_cookies", value)
                                    }
                                }
                                v.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                startActivity(v)
                            } catch (e: ActivityNotFoundException) {
                                val i = Intent(Intent.ACTION_SEND)
                                i.type = "text/plain"
                                i.setPackage(pkg)
                                i.putExtra(Intent.EXTRA_TEXT, list.joinToString("\n"))
                                i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                startActivity(i)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("LAUNCH_FAILED", e.message, null)
                        }
                    }
                    "canInstallUnknownApps" -> {
                        //「安装未知应用」授权检查（Android 8+ 口径）
                        result.success(packageManager.canRequestPackageInstalls())
                    }
                    "openUnknownAppSettings" -> {
                        // 跳系统「安装未知应用」授权页（本 app 项）
                        try {
                            val i = Intent(
                                android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                android.net.Uri.parse("package:$packageName")
                            )
                            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            startActivity(i)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("SETTINGS_FAILED", e.message, null)
                        }
                    }
                    "netRxBytes" -> {                        // 播放实时网速：本 app uid 的累计接收字节，Dart 侧每秒差分
                        val uid = android.os.Process.myUid()
                        result.success(android.net.TrafficStats.getUidRxBytes(uid))
                    }
                    "chmod" -> {
                        // 二进制插件落盘补执行位（zip 解包不保留 exec bit，
                        // docs/plugin/BINARY-PLUGIN-DESIGN.md §四；mode 缺省 0o700）
                        val path = call.argument<String>("path") ?: ""
                        val mode = call.argument<Int>("mode") ?: 448
                        try {
                            android.system.Os.chmod(path, mode)
                            result.success(true)
                        } catch (e: Exception) {
                            // 兜底：owner 执行位（部分 ROM 对数据目录 Os.chmod 受限）
                            try {
                                result.success(File(path).setExecutable(true, false))
                            } catch (e2: Exception) {
                                result.error("CHMOD_FAILED", "${e.message} / ${e2.message}", null)
                            }
                        }
                    }
                    "isEmulator" -> {
                        // 模拟器探测（MPV 已知坑提示用，fingerprint 特征）
                        val fp = Build.FINGERPRINT
                        result.success(
                            fp.startsWith("generic") ||
                                fp.contains("vbox") ||
                                fp.contains("sdk_gphone") ||
                                fp.contains("ranchu") ||
                                fp.contains("vsoc") ||
                                android.os.Build.MODEL.contains("google_sdk")
                        )
                    }
                    "isTvMode" -> {
                        // TV/盒子形态判定（docs/ui/TV-FOCUS-NAV-DESIGN.md §三
                        // 信号 1）：UiModeManager 当前 UI 模式为电视。并补
                        // 「无触摸屏」信号（2026-10-17 CM311 实锤修）：国内
                        // 盒子固件常把 UiMode 报成 NORMAL（CM311 mCurUiMode=
                        // 0x11 且无 touchscreen feature），仅看 UiMode 会让
                        // 遥控盒子拿不到焦点视觉（「遥控不知道在哪」）。
                        // 无触摸屏 = 非触摸输入设备（遥控/键鼠导航），焦点
                        // 高亮是正确默认；手机/平板/模拟器恒有触摸不受影响
                        val uiModeManager =
                            getSystemService(UI_MODE_SERVICE) as android.app.UiModeManager
                        val uiIsTv =
                            uiModeManager.currentModeType ==
                                android.content.res.Configuration.UI_MODE_TYPE_TELEVISION
                        val noTouch = !packageManager.hasSystemFeature(
                            PackageManager.FEATURE_TOUCHSCREEN
                        )
                        result.success(uiIsTv || noTouch)
                    }
                    "naturalLandscape" -> {
                        // 面板自然方向是否横屏（「跟随设备」auto 解析信号，
                        // 2026-09-25）：tv34/横屏平板等「物理横屏但非 TV 判定」
                        // 设备。rotation=0/180 时宽>高 = 自然横；被旋转过
                        // （90/270 = 传感器横持的手机）= 自然竖。仅在启动
                        // （Dart 侧一次性快照）时调用可靠——运行中被方向锁
                        // 旋转后 metrics 已污染
                        @Suppress("DEPRECATION")
                        val dm = resources.displayMetrics
                        val rotation = windowManager.defaultDisplay.rotation
                        result.success(
                            if (rotation == android.view.Surface.ROTATION_90 ||
                                rotation == android.view.Surface.ROTATION_270
                            ) dm.widthPixels < dm.heightPixels
                            else dm.widthPixels >= dm.heightPixels
                        )
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/background")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        // 后台播放前台服务：锁屏/切后台保活（听歌场景）。
                        // gw extra = 网关地址快照（在跑时通知显示「网关运行中」
                        // + 复制按钮，2026-10-13 用户要求）
                        try {
                            val i = Intent(this, BackgroundPlayService::class.java)
                            i.putExtra("gw", call.argument<String>("gw"))
                            startFgs(i)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "stop" -> {
                        stopService(Intent(this, BackgroundPlayService::class.java))
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/service_host")
            .setMethodCallHandler { call, result ->
                // 用户自定义服务前台承载（docs/plugin/SERVICES-DESIGN.md §四）：
                // keepAlive 服务运行中拉起常驻通知，全停后 stop
                when (call.method) {
                    "start" -> {
                        try {
                            val count = call.argument<Int>("count") ?: 0
                            val i = Intent(this, ServiceHostService::class.java)
                            (call.argument<List<*>>("pids") ?: emptyList<Any?>())
                                .filterIsInstance<Int>()
                                .let { i.putIntegerArrayListExtra("pids", ArrayList(it)) }
                            i.putExtra("count", count)
                            // 通知栏信息升级透传（2026-10-13）：占端口统计
                            //（运行中且声明端口的服务数 + 引用插件数）+
                            // 网关地址（网关在跑时通知显示地址+复制按钮）
                            i.putExtra("services", call.argument<Int>("services") ?: -1)
                            i.putExtra("plugins", call.argument<Int>("plugins") ?: -1)
                            i.putExtra("gw", call.argument<String>("gw"))
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                startFgs(i)
                            } else {
                                startService(i)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    }
                    "stop" -> {
                        stopService(Intent(this, ServiceHostService::class.java))
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/pip")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "enterPip" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            try {
                                val params = PictureInPictureParams.Builder()
                                    .setAspectRatio(Rational(16, 9))
                                    .build()
                                enterPictureInPictureMode(params)
                                result.success(true)
                            } catch (e: Exception) {
                                result.success(false)
                            }
                        } else {
                            result.success(false)
                        }
                    }
                    "setAspectRatio" -> {
                        // PiP 小窗比例动态更新（竖屏剧 9:16，默认 16:9）；
                        // 非法比例由 Rational 抛出，静默失败维持现值
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            try {
                                val w = call.argument<Int>("w") ?: 16
                                val h = call.argument<Int>("h") ?: 9
                                setPictureInPictureParams(
                                    PictureInPictureParams.Builder()
                                        .setAspectRatio(Rational(w, h))
                                        .build()
                                )
                                result.success(true)
                            } catch (e: Exception) {
                                result.success(false)
                            }
                        } else {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        // 后台灵动岛悬浮窗桥（docs/music/MUSIC-BALL-FUSION-DESIGN.md §七）：权限探测/
        // 授权跳转 + 退后台呈现/回前台收岛 + 后台期间曲目与播放态跟随
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/island")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isPermission" -> result.success(IslandOverlay.isPermission(this))
                    "requestPermission" -> {
                        IslandOverlay.requestPermission(this)
                        result.success(true)
                    }
                    "show", "update" -> {
                        val title = call.argument<String>("title") ?: ""
                        val cover = call.argument<String>("cover")
                        val playing = call.argument<Boolean>("playing") ?: false
                        if (call.method == "show") {
                            IslandOverlay.show(applicationContext, title, cover, playing)
                        } else {
                            IslandOverlay.update(applicationContext, title, cover, playing)
                        }
                        result.success(true)
                    }
                    "hide" -> {
                        IslandOverlay.hide()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        // 播放诊断环境快照（docs/player/HARMONY-DIAG-DESIGN.md §4.2）：只读 Build
        // 设备信息，鸿蒙 4.2 远程排查用（.os.Build 不可变，无隐私敏感项）
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/device_info")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getDeviceInfo" -> {
                        try {
                            result.success(
                                mapOf(
                                    "manufacturer" to Build.MANUFACTURER,
                                    "model" to Build.MODEL,
                                    "display" to Build.DISPLAY,
                                    "release" to android.os.Build.VERSION.RELEASE,
                                    "sdkInt" to android.os.Build.VERSION.SDK_INT,
                                    "abi" to (Build.SUPPORTED_ABIS.firstOrNull() ?: "unknown"),
                                )
                            )
                        } catch (e: Exception) {
                            // 深度定制 ROM 读 Build 异常：字段留空由 Dart 侧填 unknown
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/shot")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "captureFrame" -> {
                        val url = call.argument<String>("url") ?: ""
                        val posMs = (call.argument<Int>("positionMs") ?: 0).toLong()
                        @Suppress("UNCHECKED_CAST")
                        val headers =
                            call.argument<Map<String, String>>("headers")
                                ?: emptyMap()
                        if (url.isEmpty()) {
                            result.error("BAD_URL", "url required", null)
                            return@setMethodCallHandler
                        }
                        Thread {
                            var retriever: android.media.MediaMetadataRetriever? = null
                            try {
                                retriever = android.media.MediaMetadataRetriever()
                                retriever.setDataSource(url, headers)
                                // CLOSEST_SYNC：网络流 CLOSEST 抽帧可能极慢，
                                // 截图场景 sync 关键帧足够
                                val bmp = retriever.getFrameAtTime(
                                    posMs * 1000,
                                    android.media.MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                                )
                                if (bmp == null) {
                                    runOnUiThread {
                                        result.error("NO_FRAME", "no frame at position", null)
                                    }
                                } else {
                                    val out = java.io.ByteArrayOutputStream()
                                    bmp.compress(
                                        android.graphics.Bitmap.CompressFormat.JPEG, 92, out
                                    )
                                    bmp.recycle()
                                    val bytes = out.toByteArray()
                                    runOnUiThread { result.success(bytes) }
                                }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("SHOT_FAIL", e.message, null) }
                            } finally {
                                try {
                                    retriever?.release()
                                } catch (_: Exception) {
                                }
                            }
                        }.start()
                    }
                    else -> result.notImplemented()
                }
            }
        // 系统通知权限桥（Android 13+ POST_NOTIFICATIONS，音乐媒体通知）：
        // targetSdk 28 的一次性系统弹窗点拒后永不重弹，Dart 侧 MediaNotif 在
        // 起播时经此通道探测/申请（每次安装只主动弹一次，见 MediaNotif 注释）
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.dsplayer/media_notif")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isEnabled" -> result.success(
                        // NotificationManagerCompat 兼容 API < 24（恒 true），免版本判断
                        Build.VERSION.SDK_INT < 33 ||
                            NotificationManagerCompat.from(this).areNotificationsEnabled()
                    )
                    "request" -> {
                        // 结果不回调：授予后下一轮 notify（进度 1s 节流）即重评显示，
                        // Dart 侧以 Pref.musicNotifAsked 防重入
                        if (Build.VERSION.SDK_INT >= 33) {
                            requestPermissions(
                                arrayOf(Manifest.permission.POST_NOTIFICATIONS), 0x7004)
                        }
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
