import 'dart:async' show Timer, runZonedGuarded, unawaited;
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:ds_player/km/km_selfcheck.dart';
import 'package:audio_service/audio_service.dart' as mas;
import 'package:ds_player/common/constants.dart';
import 'package:ds_player/common/widgets/back_detector.dart';
import 'package:ds_player/common/widgets/custom_toast.dart';
import 'package:ds_player/common/widgets/spin_loading_view.dart';
import 'package:ds_player/common/widgets/scale_app.dart';
import 'package:ds_player/common/widgets/scroll_behavior.dart';
import 'package:ds_player/http/init.dart';
import 'package:ds_player/models/common/filter_display.dart';
import 'package:ds_player/models/common/theme/theme_color_type.dart';
import 'package:ds_player/models/common/ui_form.dart';
import 'package:ds_player/plugin/mpv_kernel/utils/fullscreen.dart';
import 'package:ds_player/router/app_pages.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:ds_player/services/automation/debug_automation.dart';
import 'package:ds_player/services/history_service.dart';
import 'package:ds_player/services/media/image_cache.dart';
import 'package:ds_player/services/music/local_music_service.dart';
import 'package:ds_player/services/music/music_controller.dart';
import 'package:ds_player/services/music/music_download_service.dart';
import 'package:ds_player/services/music/music_favorite_service.dart';
import 'package:ds_player/services/music/music_radar_service.dart';
import 'package:ds_player/services/music/music_media_handler.dart';
import 'package:ds_player/pages/music/music_overlay_host.dart';
import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/services/player/audio_session.dart';
import 'package:ds_player/services/cast/cast_service.dart';
import 'package:ds_player/services/automation/desktop_tray.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/pages/detail/detail_controller.dart' show DetailArgs;
import 'package:ds_player/pages/log/log_overlay_host.dart';
import 'package:ds_player/router/app_pages.dart' show Routes;
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/web/web_window_bridge.dart';
import 'package:ds_player/services/backup/backup_service.dart';
import 'package:ds_player/utils/data_guard.dart';
import 'package:ds_player/services/py_plugin/py_incoming_service.dart';
import 'package:ds_player/services/qjs_plugin/qjs_engine_ipc.dart';
import 'package:ds_player/services/qjs_plugin/qjs_engine_host.dart'
    show runQjsEngine;
import 'package:ds_player/services/t4/parse_manager.dart';
import 'package:ds_player/services/t4/sniffer.dart' show SnifferService;
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/box_backup.dart';
import 'package:ds_player/utils/pc_flat_support.dart';
import 'package:ds_player/utils/calc_window_position.dart';
import 'package:ds_player/utils/extension/core_palettes_ext.dart';
import 'package:ds_player/utils/extension/theme_ext.dart';
import 'package:ds_player/utils/path_utils.dart';
import 'package:ds_player/utils/history_backup.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/wide_layout.dart' show resolveUiForm;
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/nomedia_guard.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/theme_utils.dart';
import 'package:dynamic_color/dynamic_color.dart' show DynamicColorPlugin;
import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:flutter_localizations/flutter_localizations.dart' as fll;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_displaymode/flutter_displaymode.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';
import 'package:screen_brightness_platform_interface/screen_brightness_platform_interface.dart';
import 'package:window_manager/window_manager.dart' hide calcWindowPosition;

import 'package:ds_player/services/gateway/local_gateway.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/log/file_error_sink.dart';
import 'package:ds_player/services/gateway/gateway_home.dart';
import 'package:ds_player/services/infra/app_screenshot.dart';
import 'package:ds_player/services/log/log_bus.dart';
import 'package:ds_player/services/log/log_settings.dart';
import 'package:ds_player/services/log/log_level.dart';
import 'package:ds_player/services/log/log_record.dart';

EdgeInsets? tmpPadding;

/// 冷启动入口路由（docs/ui/CHILD-LOCK-DESIGN.md §3）：童锁开启时先落锁页。
/// `DS_SELFTEST` 自测旁路——自测要直达详情页，被锁页拦住会让发布前自测全挂；
/// release 包不存在该环境变量，线上无绕过面（debug 旁路仅影响本机自测）。
String initialRoute() {
  if (!Pref.childLockEnabled) return Routes.shell;
  if (Platform.environment['DS_SELFTEST'] != null) return Routes.shell;
  return Routes.childLock;
}

/// SmartDialog 全局 loading 构建（无进度场景）：统一四点合图 spinner
/// （loading.png + 文案，2026-10-17 用户要求统一——此前进度圆弧版
/// LoadingWidget 的进度值全仓无写入点恒 0，属死功能，已随本笔删除）
Widget _loadingBuilder(String msg) => SpinLoadingView(msg);

Future<void> _initTmpPath() async {
  tmpDirPath = (await getTemporaryDirectory()).path;
}

/// 锁屏解锁后 Android 会重置状态栏外观（图标亮度失忆/透明底蒙纱），而
/// 无 AppBar 的页面（主 tab/详情页）在 surface 不重建时没有重绘帧去触发
/// AnnotatedRegion 重发——resume 时主动补发。导航栏各字段留 null 不碰：
/// 运行期基准由 ShellPage 常驻 region 管理（勿在此重复声明，两处打架）。
/// 实现已中立化上提 fullscreen.dart（图片查看器等盖层路由退出时复用同
/// 一恢复逻辑，勿在此处再写第二份）
void _recoverSystemBars() {
  unawaited(recoverSystemBarsToShellDefault());
}

Future<void> _initAppPath() async {
  appSupportDirPath = (await getApplicationSupportDirectory()).path;
}

Future<void> _fatalLog(Object e, StackTrace s) async {
  debugPrint('FLUTTER-FATAL: $e');
  // install 之前的早期 fatal（如 GStorage.init 失败）直接喂落盘通道——
  // FileErrorSink 不依赖 Hive/Pref；install 后 FlutterError/异步兜底外层
  // 已记过 LogBus/sink，这里跳过防双写（docs/infra/LOGGER-DESIGN.md §5.4）
  if (!LogBus.installed) {
    FileErrorSink.writeSync(
      LogRecord(
        seq: 0,
        time: DateTime.now(),
        level: LogLevel.error,
        tag: 'crash',
        message: '$e',
        detail: s.toString(),
      ),
    );
  }
  Audit.crash('$e');
}

/// `:qjs` 引擎进程入口（Android 侧 `QjsEngineService` 以
/// `DartExecutor.DartEntrypoint("qjsMain")` 引导 headless engine）。
///
/// **必须定义在 root library（本文件）**：Flutter 的 entrypoint 解析只在 root
/// library 里查顶层函数（Dart_RootLibrary + Dart_GetClosure）——定义在
/// `qjs_engine_host.dart` 会报 "Could not resolve main entrypoint function" 且
/// 入口永不执行（2026-09-20 模拟器实锤）。`@pragma('vm:entry-point')` 保证 AOT
/// 下不被 tree-shake（原生只按函数名调用，Dart 侧零调用点）。
@pragma('vm:entry-point')
void qjsMain() => runQjsEngine();

void main() {
  // zone 外逃逸错误（HARMONY-DIAG-DESIGN §3.3）：同 'crash' 通道收敛——
  // PlatformDispatcher.onError 只兜异步回调，zone handler 兜其余逃逸。
  // 整个启动序列必须进同一 zone：ensureInitialized 与 runApp 跨 zone 会在
  // debug 下每次启动刷「Zone mismatch」FLUTTER-FATAL（2026-09-26 日志实锤）
  //
  // handler 双重防护（七期实锤）：GStorage.init 之前的早期异常触发本
  // handler 时，LogBus.log → Pref.logEnabled → GStorage.setting（late 未
  // 初始化）二次炸——原始异常被掩盖且 await 链断裂 runApp 未达 = 白屏
  // 挂死。LogBus 不可用时降级 _fatalLog 直出
  runZonedGuarded<void>(_bootstrap, (e, s) {
    try {
      LogBus.instance.log(
        LogLevel.error,
        'crash',
        '未捕获区域错误: $e',
        detail: s.toString(),
      );
    } catch (_) {
      debugPrint('[DSDEBUG] LogBus 未就绪，crash 通道降级: $e');
    }
    _fatalLog(e, s);
  });
}

Future<void> _bootstrap() async {
  GatewayHome.startedAt = DateTime.now();
  FlutterError.onError = (details) {
    _fatalLog(details.exception, details.stack ?? StackTrace.current);
    // stackTrace 必须显式传 details.stack：默认 StackTrace.current 是
    // reportError 时刻的栈，业务 build 帧已退出全丢（2026-10-03 红屏
    // RangeError 只有框架帧无法定位的教训）
    debugPrintStack(
      label: details.exception.toString(),
      maxFrames: 40,
      stackTrace: details.stack,
    );
    // 附 widget 侧上下文（informationCollector）：「Obx 被标脏」这类错误的
    // exception.toString() 只有类型名，靠这段才能定位是哪个 Obx
    //（2026-09-20 导出流程实锤：加它之前完全无法定位）
    final info = details.informationCollector?.call();
    if (info == null) return;
    for (final node in info) {
      debugPrint('  [flutter-error] ${node.toString().trim()}');
    }
  };
  ScaledWidgetsFlutterBinding.ensureInitialized();
  // PC 数据根扁平化（2026-10-10 用户拍板）：shim 必须先于一切
  // getApplicationSupportDirectory 安装，迁移必须先于一切路径消费者
  PcFlatSupport.install();
  // Android 本体 Exo-only：mpv/ffmpeg so 已打包剔除，这里初始化会因找不到
  // libmpv.so 抛异常卡死启动（白屏）；MPV 插件场景由
  // KernelPluginManager.ensureMpvLoaded 带参初始化并兜底回退。
  // Windows 同理（PC 拆包 P2）：libmpv 已剔出本体，启动期不 eager 初始化——
  // 未装 mpv-win 插件时这里必抛；由 ensureMpvLoaded 探插件后带路径初始化
  // （MediaKit._initialized 闭锁以首次有效调用为准）。
  if (!Platform.isAndroid && !Platform.isWindows) MediaKit.ensureInitialized();
  // 启动并行化（PERF B0-7）：包信息先发起与路径初始化并行跑，收割时再
  // 容错——省一次平台通道串行往返（失败语义与原 try-catch 一致）
  final pkgFuture = PackageInfo.fromPlatform();
  await _initAppPath();
  // 旧布局（%APPDATA%\com.dsplayer\ds_player\…）一次性上提迁移
  await migratePcFlatDataRoot(appSupportDirPath);
  // 错误日志落盘通道（docs/infra/LOGGER-DESIGN.md §5.4）：不依赖 Hive/Pref，
  // 刻意放在 GStorage.init 之前——最早的存储失败也能落盘；顺带一次性迁移
  // 旧 files/crash.log → logs/crash-legacy.log
  FileErrorSink.init(appSupportDirPath);
  unawaited(PlatformUtils.initEmulatorCheck());
  // 版本号单一来源：pubspec → 包清单 → PackageInfo 回填（关于页/侧栏显示用）
  try {
    Constants.appVersion = (await pkgFuture).version;
  } catch (_) {}
  try {
    await GStorage.init();
  } catch (e, s) {
    // box 被写坏（进程被杀等）会让启动永久失败：删库重建降级保底（丢本地数据）。
    // 原始错误先落盘，便于事后区分「真损坏」与「瞬时失败误删」。
    _fatalLog('GStorage.init failed: $e', s);
    try {
      await GStorage.reset();
      await GStorage.init();
    } catch (e2, s2) {
      _fatalLog('GStorage re-init failed: $e2', s2);
      // 保底退出前尽力排空 L1 快照队列（G3）：box 未开时内部静默
      try {
        await DataGuard.flushAll();
      } catch (_) {}
      exit(0);
    }
  }
  // 六箱 L1 防损还原（G2c，BACKUP-RESTORE-DESIGN §四）：hive_ce 静默清空
  // 后的整箱还原。setting/video/historyWord 必须紧跟 GStorage.init——下方
  // Pref.uiScale 已在读 setting，晚了读到空箱（红线 4 时序锚点）。
  for (final b in [
    BoxBackups.setting,
    BoxBackups.video,
    BoxBackups.historyWord,
  ]) {
    // 六箱 L1 防损还原（G2c，BACKUP-RESTORE-DESIGN §四）：hive_ce 静默清空
    // 后的整箱还原。setting/video/historyWord 必须紧跟 GStorage.init——下方
    // Pref.uiScale 已在读 setting，晚了读到空箱（红线 4 时序锚点）
    final n = b.restoreIfNeeded();
    if (n > 0) debugPrint('[box-backup] restored ${b.boxName}: $n entries');
  }
  // 悬浮日志汇聚层：接管 debugPrint（release 不接管）+ FlutterError 落 E 级
  //（docs/infra/LOGGER-DESIGN.md §3.2/§5.3）。须在 GStorage.init 后（Pref 就绪）
  // 、runApp 前；再补 zone 外异步错误的兜底口。
  LogBus.install();
  PlatformDispatcher.instance.onError = (e, s) {
    LogBus.instance.log(
      LogLevel.error,
      'crash',
      '未捕获异步错误: $e',
      detail: s.toString(),
    );
    Audit.crash('$e');
    _fatalLog(e, s);
    return true;
  };
  ScaledWidgetsFlutterBinding.instance.scaleFactor = Pref.uiScale;
  // 筛选显示方式响应式镜像初始化（box 恢复后、页面构建前；切点见上方
  // 红线 4 时序锚点）：页面显隐订阅 notifier 而非直读 Pref；折叠态同机制
  filterDisplayNotifier.value = Pref.filterDisplay;
  filterCollapsedNotifier.value = Pref.filterCollapsed;
  // 折叠态落盘单点收口：UI（FilterBar）只写 notifier，组件层零存储依赖
  // （单测免 Hive）；开关值变化即落盘
  filterCollapsedNotifier.addListener(
    () => Pref.filterCollapsed = filterCollapsedNotifier.value,
  );
  DebugAutomation.register(); // debug 自动化通道（release no-op）
  // TV 焦点导航自动化（docs/ui/TV-FOCUS-NAV-DESIGN.md §九）：把「焦点
  // 移动」也变成可按 id 驱动的语义——TV 体验进回归脚本的唯一路径。
  // 常驻注册（FocusManager 全局，无页面生命周期）；触摸设备无副作用
  UiActions.bindScope('tv', {
    'tv.focus.next': () => FocusManager.instance.primaryFocus?.nextFocus(),
    'tv.focus.prev': () => FocusManager.instance.primaryFocus?.previousFocus(),
    for (final e in const <String, TraversalDirection>{
      'up': TraversalDirection.up,
      'down': TraversalDirection.down,
      'left': TraversalDirection.left,
      'right': TraversalDirection.right,
    }.entries)
      'tv.focus.${e.key}': () => _focusDirection(e.value),
    'tv.enter': _activateFocused,
  });
  // :qjs 引擎进程隔离（docs/plugin/QJS-PROCESS-ISOLATION-DESIGN.md §3.1）：
  // 装死亡感知回调（DeathRecipient 经 Kotlin 桥回传），Android 专属
  if (Platform.isAndroid) QjsEngineIpc.install();
  // 本地网关（9978 顺延端口，/proxy 源代理；docs/infra/LOCAL-PROXY-MCP-DESIGN.md）：
  // 异步启动不阻塞首帧；桌面同样可用（worker/播放器都在本机）
  if (Platform.isAndroid || Platform.isWindows || Platform.isLinux) {
    unawaited(LocalGateway.instance.start());
  }
  // 生命周期兜底：退后台拍站点配置快照（native crash 杀进程时不丢配置）；
  // 回前台补发状态栏样式（锁屏解锁后 Android 重置状态栏外观，见 _recoverSystemBars）；
  // 后台灵动岛悬浮窗随退/回切换（岛形胶囊形态 + 后台开关开时呈现，融合篇 §七）
  AppLifecycleListener(
    onHide: () {
      // L1 防损层统一拍点（G3）：全部备份实例退后台各拍一次快照
      DataGuard.snapshotAll();
      if (Get.isRegistered<MusicController>()) {
        MusicController.to.syncIslandOverlay(true);
      }
    },
    // 单语句 lambda 直接 tearoff（unnecessary_lambdas）
    onPause: DataGuard.snapshotAll,
    onResume: () {
      if (PlatformUtils.isMobile) _recoverSystemBars();
      // sdcard/dsplayer .nomedia 守卫：被误删后回前台自动补（utils/nomedia_guard.dart）
      unawaited(ensureDsPlayerNoMedia());
      if (Get.isRegistered<MusicController>()) {
        MusicController.to.syncIslandOverlay(false);
      }
    },
  );
  // 图片缓存内存压力响应（docs/ui/VOD-PERF-OPT-DESIGN.md P1-5，对标 onTrimMemory）：
  // AppLifecycleListener 无 onMemoryPressure，全局 WidgetsBindingObserver 挂一次
  // （勿逐页挂）——系统压力清引擎解码缓存+裁字节 LRU；退后台只裁字节 LRU，
  // resumed 不动让缓存自然回填
  WidgetsBinding.instance.addObserver(_ImageMemoryTrimObserver());
  // 临时目录与 box 初始化无依赖（PERF B0-7）：随 GStorage 并行
  unawaited(_initTmpPath());

  // sdcard/dsplayer .nomedia 守卫（utils/nomedia_guard.dart）：防止缓存/
  // 下载的 ts 分段等被系统相册误扫；启动 + resume 双点确保，不阻塞启动
  unawaited(ensureDsPlayerNoMedia());

  // L2 每日自动快照（BACKUP-RESTORE-DESIGN §5.3）：避开启动竞态延迟 30s，
  // 每日首次启动拍一份（指纹无变化只拍数据）
  unawaited(
    Future<void>.delayed(
      const Duration(seconds: 30),
      BackupService.maybeAutoSnapshot,
    ),
  );

  // 匿名使用统计（DISCLAIMER.md §9.1）刻意不在启动期调度：上报由功能埋点
  // 触发（详情页/电视页打开时一次整数比较，services/media/traffic_stat.dart），
  // 启动时刻零请求零计时——勿在此处加回调用

  // 观看历史崩溃兜底（lib/utils/history_backup.dart）：强杀撞写盘 →
  // hive_ce 静默清空实锤（2026-09-26），box 空且 JSON 快照在时整箱还原；
  // 必须在 HistoryService 注册前（onInit._load 读箱）
  final historyRestored = HistoryBackup.restoreIfNeeded();
  if (historyRestored > 0) {
    debugPrint('[history-backup] restored $historyRestored entries');
  }

  // 六箱 L1 防损还原下半（G2c）：favorite/novelShelf/musicFav 与 history
  // 同点——各 service 注册（onInit 读箱）之前
  for (final b in [
    BoxBackups.favorite,
    BoxBackups.novelShelf,
    BoxBackups.musicFav,
  ]) {
    final n = b.restoreIfNeeded();
    if (n > 0) debugPrint('[box-backup] restored ${b.boxName}: $n entries');
  }

  // 全局服务
  Get
    ..put(SiteController())
    ..put(FavoriteService())
    ..put(HistoryService())
    ..put(NovelDownloadService())
    ..put(ParseManager())
    ..put(PyIncomingService()) // 外部「用 DsPlayer 打开」py 文件的接收端
    ..put(MusicFavoriteService())
    ..put(LocalMusicService())
    ..put(MusicDownloadService())
    ..put(MusicRadarService())
    ..put(MusicController())
    ..put(KmSelfCheck()) // km fork 启动自检
    ..put(CastService()); // DLNA 投屏控制点（docs/player/DLNA-CAST-DESIGN.md）

  T4Request.init();

  // Web 多开窗口桥（docs/web/WEB-WINDOW-DESIGN.md v2）：原生 WebWindowActivity
  // 的 ds 桥信封转发到本引擎处理（req/store/openVod/播放全能力保留）
  WebWindowBridge.init();

  if (PlatformUtils.isMobile) {
    if (Platform.isAndroid) {
      // TV 形态判定先行（isTvMode 原生信号）：界面模式 auto 解析
      // （TV→横屏模式）与焦点高亮策略都依赖它；失败兜底 false 不阻塞
      await PlatformUtils.initFormFactor();
      await setupAudioSession();
      // audio_service 必须在 runApp 前完成（docs/music/MUSIC-PLAYER-DESIGN.md §八）：
      // 通知栏「音乐播放」渠道 + 暂停即退出前台服务态；失败兜底不阻塞启动
      // （音乐开关默认关，引擎未 init 时详情页分流不会接管）
      try {
        MusicMediaHandler.attach(
          await mas.AudioService.init(
            builder: MusicMediaHandler.new,
            config: const mas.AudioServiceConfig(
              // v2（MainActivity.ensureMusicNotificationChannel 预占坑配套）：
              // 旧渠道固化的 IMPORTANCE_LOW+PRIVATE 无法代码更新，部分 ROM
              // 锁屏不显示——换新 ID 由原生预创建 DEFAULT+PUBLIC，audio_service
              // 见同 ID 存在即跳过创建。改渠道 ID 必须两处同步。
              androidNotificationChannelId: 'com.dsplayer.music.v2',
              androidNotificationChannelName: '音乐播放',
              // ongoing=false + stopForegroundOnPause=false（设计 §八 原组合
              // true/true 实锤冲突：暂停即 stopForeground → 进程冻结 → 通知
              // 按钮图标冻结旧态、点击无效、后台广播失效；包 assert 禁止
              // ongoing=true 与 stopForeground=false 并存）——通知可被滑除
              // （等价用户主动关闭），下次状态变化自动重建
              androidNotificationOngoing: false,
              androidStopForegroundOnPause: false,
            ),
          ),
        );
      } catch (e) {
        debugPrint('AudioService.init failed: $e');
      }
    }
    // 界面模式方向锁（docs/ui/TV-FOCUS-NAV-DESIGN.md §3.1）：竖屏解析
    // 维持既有平板 horizontalScreen 分支（零回归），横屏模式锁双横向
    await applyUiFormOrientation();
  } else if (Platform.isMacOS) {
    await setupAudioSession();
  }

  SmartDialog.config.toast = SmartConfigToast(displayType: .onlyRefresh);

  if (PlatformUtils.isMobile) {
    // 横屏界面模式（TV 沉浸布局）：状态栏常驻隐藏——edgeToEdge 会恢复
    // overlays，把 applyUiFormOrientation 的 hideSystemBar 拉回来（横屏
    // 状态栏常驻的根因，2026-09-24 用户拍板）
    if (resolveUiForm() == UiForm.landscape) {
      hideSystemBar();
    } else {
      SystemChrome.setEnabledSystemUIMode(.edgeToEdge);
    }
    SystemChrome.setSystemUIOverlayStyle(
      // 启动时按主题亮度定系统栏图标色（运行中切换由 AppBar AnnotatedRegion 跟随）；
      // 夜场深底必须配浅色图标，钉死深色图标会不可见（docs/ui/UI-REDESIGN-PHASE3.md §六.7）
      SystemUiOverlayStyle(
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: AppColors.isDark
            ? Brightness.light
            : Brightness.dark,
        systemNavigationBarIconBrightness: AppColors.isDark
            ? Brightness.light
            : Brightness.dark,
        systemNavigationBarContrastEnforced: false,
      ),
    );
    if (Platform.isAndroid) {
      FlutterDisplayMode.supported.then((mode) {
        FlutterDisplayMode.setPreferredMode(DisplayMode.auto);
      });
    } else {
      ScreenBrightnessPlatform.instance.setAutoReset(false);
    }
  } else if (PlatformUtils.isDesktop) {
    // TV 形态基建桌面同样走（tvLike 焦点高亮策略）；Android 专属通道在
    // initFormFactor 内部自分流，桌面直接返回
    await PlatformUtils.initFormFactor();
    FocusManager.instance.addEarlyKeyEventHandler(_onKeyEvent);

    await windowManager.ensureInitialized();

    final windowOptions = WindowOptions(
      // TV 式横屏形态最小窗（TV Rail 12 项自适应收缩最低 ~400dp 高）
      minimumSize: const Size(640, 432),
      skipTaskbar: false,
      titleBarStyle: Pref.showWindowTitleBar
          ? TitleBarStyle.normal
          : TitleBarStyle.hidden,
      title: Constants.appName,
    );
    windowManager.waitUntilReadyToShow(windowOptions, () async {
      final stored = Pref.windowSize;
      // 默认尺寸屏幕自适应（2026-09-23）：按 9:16 竖屏比例 + 可视区 90%
      // 计算并居中，取代硬编码 720x1080（小屏越界/大屏过小）。用户手动
      // 调整后由 _WindowStatePersister 落盘，下次走 stored 分支
      final windowSize = stored != null && stored.length >= 2
          ? Size(stored[0], stored[1])
          : await calcDefaultWindowSize();
      await windowManager.setBounds(
        await calcWindowPosition(windowSize) & windowSize,
      );
      if (Pref.isWindowMaximized) await windowManager.maximize();
      await windowManager.show();
      await windowManager.focus();
      _WindowStatePersister.attach();
    });
    // 桌面托盘（Windows，2026-10-16 用户诉求）：点 X 默认最小化到托盘
    // （进程/服务保持运行），托盘菜单退出走完整清算（停服务/worker/py
    // 子进程，退出即端口净空）。主窗口句柄在 runner 启动期已创建，
    // 此处只装监听/图标；非 Windows 平台函数内自短路
    await DesktopTray.init();
  }

  if (Pref.dynamicColor) {
    await MyApp.initPlatformState();
  }

  runApp(const MyApp());
  unawaited(KmSelfCheck.to.start()); // km fork：不阻塞首页

  // 自测钩子：DS_SELFTEST=detail 启动后自动进「首个分类 → 首个影片 → 播放」，
  // 用于发布前端到端验证（正常使用不受影响）。
  if (Platform.environment['DS_SELFTEST'] == 'detail') {
    _selfTestDetail();
  }
}

Future<void> _selfTestDetail() async {
  await Future<void>.delayed(const Duration(seconds: 2));
  try {
    var site = SiteController.to.current.value;
    // 自测优先选含电视直链的官方源
    final cctv = SiteController.to.sites
        .where((s) => s.name.contains('央视'))
        .firstOrNull;
    if (cctv != null) site = cctv;
    if (site == null) {
      debugPrint('[selftest] no site configured');
      return;
    }
    final client = T4Client(site);
    final home = await client.home().timeout(const Duration(seconds: 30));
    final vod = home?.list.firstOrNull;
    if (vod == null) {
      debugPrint('[selftest] no vod found');
      return;
    }
    debugPrint('[selftest] open detail: ${vod.vodName}');
    Get.toNamed(
      Routes.detail,
      arguments: DetailArgs(siteKey: site.key, vod: vod),
    );
  } catch (e) {
    debugPrint('[selftest] failed: $e');
  }
}

KeyEventResult _onKeyEvent(KeyEvent event) {
  if (event.logicalKey == .escape && event is KeyDownEvent) {
    _onBack();
    return .handled;
  }
  return .ignored;
}

/// TV 自动化：方向遍历派发给当前焦点（main 的 tv.* UiActions scope 消费；
/// 走 SDK Actions 保证与真实遥控同路径——Shortcuts/Actions 语义一致）
void _focusDirection(TraversalDirection direction) {
  final node = FocusManager.instance.primaryFocus;
  if (node?.context == null) return;
  Actions.invoke(node!.context!, DirectionalFocusIntent(direction));
}

/// TV 自动化：OK/激活当前焦点项
void _activateFocused() {
  final node = FocusManager.instance.primaryFocus;
  if (node?.context == null) return;
  Actions.invoke(node!.context!, const ActivateIntent());
}

void _onBack() {
  // 悬浮日志窗/弹层收窗优先级最高（审计第二批 §四.8）：窗口开着时返回键
  // 先收窗，其次才是 SmartDialog 弹层与页面返回
  final backHandler = LogSettings.backHandler;
  if (backHandler != null && backHandler()) return;

  if (SmartDialog.checkExist()) {
    SmartDialog.dismiss();
    return;
  }

  final route = Get.routing.route;
  if (route is GetPageRoute) {
    if (route.popDisposition == .doNotPop) {
      route.onPopInvokedWithResult(false, null);
      return;
    }
  }

  final navigator = Get.key.currentState!;
  if (navigator.canPop()) {
    navigator.pop();
  }
}

/// 桌面窗口尺寸/位置/最大化态持久化（2026-09-23：此前三个 getter 全仓
/// **无写入点**——用户调过窗口重启即丢，默认尺寸又硬编码 720x1080）。
/// 拖动/缩放结束后防抖 400ms 落盘；最大化态单独记（还原尺寸不受影响）。
class _WindowStatePersister with WindowListener {
  static _WindowStatePersister? _instance;
  static void attach() {
    if (_instance != null) return;
    _instance = _WindowStatePersister._();
    windowManager.addListener(_instance!);
  }

  _WindowStatePersister._();
  Timer? _debounce;

  void _schedule() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), _save);
  }

  Future<void> _save() async {
    try {
      if (await windowManager.isMaximized()) {
        Pref.isWindowMaximized = true;
        return; // 最大化期间不覆写还原尺寸
      }
      Pref.isWindowMaximized = false;
      final size = await windowManager.getSize();
      if (size.width > 0 && size.height > 0) {
        GStorage.setting.put(SettingBoxKey.windowSize, [
          size.width,
          size.height,
        ]);
      }
      final pos = await windowManager.getPosition();
      GStorage.setting.put(SettingBoxKey.windowPosition, [pos.dx, pos.dy]);
    } catch (_) {}
  }

  @override
  void onWindowResized() => _schedule();

  @override
  void onWindowMoved() => _schedule();

  @override
  void onWindowMaximize() {
    Pref.isWindowMaximized = true;
  }

  @override
  void onWindowUnmaximize() {
    Pref.isWindowMaximized = false;
    _schedule();
  }
}

/// 图片缓存内存响应（docs/ui/VOD-PERF-OPT-DESIGN.md P1-5，对标 Glide
/// onTrimMemory）：系统压力（onTrimMemory 多档合并信号）清引擎解码缓存 +
/// 字节 LRU 裁到 25%；退后台（paused）只裁字节 LRU。挂全局一次，勿逐页。
class _ImageMemoryTrimObserver with WidgetsBindingObserver {
  @override
  void didHaveMemoryPressure() => T4ImageCache.trimMemory();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      // 只裁字节 LRU，不清引擎缓存——退后台是常态操作，回前台继续滚
      T4ImageCache.trimMemory(clearEngineCache: false);
    }
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  static ColorScheme? _light, _dark;

  /// 动态取色是否实际生效（开关开 且 系统调色板已就绪）。
  /// _light/_dark 仅进程启动时（开关已开）或运行中打开开关时获取——
  /// UI（外观页主题色网格禁用态等）应以本判定为准
  static bool get dynamicColorActive =>
      _light != null && _dark != null && Pref.dynamicColor;

  static (ThemeData, ThemeData) getAllTheme() {
    final dynamicColor = dynamicColorActive;
    final seedIndex = Pref.customColor.clamp(0, colorThemeTypes.length - 1);
    AppColors.applyThemeColor(seedIndex);
    late final brandColor = colorThemeTypes[seedIndex].color;
    late final variant = Pref.schemeVariant;
    return (
      ThemeUtils.lightTheme = ThemeUtils.getThemeData(
        colorScheme: dynamicColor
            ? _light!
            : brandColor.asColorSchemeSeed(variant, .light),
        isDynamic: dynamicColor,
      ),
      ThemeUtils.darkTheme = ThemeUtils.getThemeData(
        isDark: true,
        colorScheme: dynamicColor
            ? _dark!
            // 夜场 seed 走提亮规则：原色在暗底对比度不足（docs/ui/UI-REDESIGN-PHASE3.md §三）
            : AppColors.resolvePrimary(
                brandColor,
                Brightness.dark,
              ).asColorSchemeSeed(variant, .dark),
        isDynamic: dynamicColor,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 监听外观版本号：主题色/模式/背景等变化时 bump（ThemeUtils.bumpRevision）
    // → 重新生成 ThemeData 并下发（Get.appUpdate/forceAppUpdate 都够不到
    // MyApp.build 的 ThemeData 生成——2026-09-27 主题色不随背景刷新实锤）
    return ValueListenableBuilder<int>(
      valueListenable: ThemeUtils.revision,
      builder: (context, _, _) {
        final (light, dark) = getAllTheme();
        return GetMaterialApp(
          navigatorKey: SnifferService.navigatorKey,
          title: Constants.appName,
          theme: light,
          darkTheme: dark,
          themeMode: ThemeUtils.themeMode = Pref.themeMode,
          // 双注册：material_ui 的 fork 组件需要 fork 类型 localizations，
          // 官方组件需要官方类型（缺一会导致 debug 断言崩溃/本地化缺失）
          localizationsDelegates: const [
            ...GlobalMaterialLocalizations.delegates,
            fll.GlobalMaterialLocalizations.delegate,
            fll.GlobalWidgetsLocalizations.delegate,
            fll.GlobalCupertinoLocalizations.delegate,
          ],
          locale: const Locale("zh", "CN"),
          fallbackLocale: const Locale("zh", "CN"),
          supportedLocales: const [Locale("zh", "CN"), Locale("en", "US")],
          initialRoute: initialRoute(),
          getPages: Routes.getPages,
          defaultTransition: Transition.cupertino,
          builder: FlutterSmartDialog.init(
            toastBuilder: CustomToast.new,
            loadingBuilder: _loadingBuilder,
            notifyStyle: const FlutterSmartNotifyStyle(
              warningBuilder: NotifyWarning.new,
            ),
            builder: _builder,
          ),
          navigatorObservers: [
            FlutterSmartDialog.observer,
            MusicRouteObserver.instance,
          ],
          scrollBehavior: PlatformUtils.isDesktop
              ? const CustomScrollBehavior()
              : null,
        );
      },
    );
  }

  static Widget _builder(BuildContext context, Widget? child) {
    final uiScale = Pref.uiScale;
    final mediaQuery = MediaQuery.of(context);
    final textScaler = TextScaler.linear(Pref.defaultTextScale);
    // 截图挂点（MCP app_screenshot，AICHAT-REMOTE-DESIGN §4.4）：builder 层
    // 包 RepaintBoundary，网关侧经 key 取 RenderRepaintBoundary.toImage——
    // 3.47 的 RenderView 无 paintBoundary，这是唯一稳定截图面
    child = RepaintBoundary(key: AppScreenshot.boundaryKey, child: child!);
    if (uiScale != 1.0) {
      child = MediaQuery(
        data: mediaQuery.copyWith(
          textScaler: textScaler,
          size: mediaQuery.size / uiScale,
          padding: tmpPadding ?? mediaQuery.padding / uiScale,
          viewInsets: mediaQuery.viewInsets / uiScale,
          viewPadding: tmpPadding ?? mediaQuery.viewPadding / uiScale,
          devicePixelRatio: mediaQuery.devicePixelRatio * uiScale,
        ),
        child: child,
      );
    } else {
      child = MediaQuery(
        data: mediaQuery.copyWith(
          textScaler: textScaler,
          padding: tmpPadding,
          viewPadding: tmpPadding,
        ),
        child: child,
      );
    }
    if (PlatformUtils.isDesktop) {
      return BackDetector(
        onBack: _onBack,
        child: LogOverlayHost(
          child: MusicOverlayHost(
            child: AppBackground.globalWrapper(context, child),
          ),
        ),
      );
    }
    // 悬浮日志层必须在本层 MediaQuery 覆盖之内（§4.4）：挂外面拿不到
    // uiScale/textScaler 缩放后的尺寸，用户设了缩放会按钮/窗口错位
    return LogOverlayHost(
      // 音乐悬浮球/迷你条同层挂载（不吞页面事件，各自 Positioned 命中）
      child: MusicOverlayHost(
        child: AppBackground.globalWrapper(context, child),
      ),
    );
  }

  /// from [DynamicColorBuilderState.initPlatformState]
  ///
  /// 返回取色来源：'palette'=系统壁纸 Material You 调色板；'accent'=系统
  /// 强调色 fallback（MIUI/HyperOS 等不暴露壁纸调色板的 ROM 走此路径，
  /// 恒为系统主题色而非壁纸色，UI 据此如实提示）；null=取色失败（此时
  /// 开关已被自动写回 false）
  static Future<String?> initPlatformState() async {
    if (_light != null || _dark != null) return 'palette';
    try {
      final colors = await DynamicColorPlugin.channel.invokeMethod(
        DynamicColorPlugin.methodName,
      );

      if (colors != null) {
        final corePalettes = CorePalettesExt.fromList(colors.toList());
        if (kDebugMode) {
          debugPrint('dynamic_color: Core palette detected.');
        }
        _light = corePalettes.toColorScheme();
        _dark = corePalettes.toColorScheme(brightness: Brightness.dark);
        return 'palette';
      }
    } on PlatformException {
      if (kDebugMode) {
        debugPrint('dynamic_color: Failed to obtain core palette.');
      }
    }

    try {
      final Color? accentColor = await DynamicColorPlugin.getAccentColor();

      if (accentColor != null) {
        if (kDebugMode) {
          debugPrint('dynamic_color: Accent color detected.');
        }
        final variant = Pref.schemeVariant;
        _light = accentColor.asColorSchemeSeed(variant, .light);
        _dark = accentColor.asColorSchemeSeed(variant, .dark);
        return 'accent';
      }
    } on PlatformException {
      if (kDebugMode) {
        debugPrint('dynamic_color: Failed to obtain accent color.');
      }
    }
    if (kDebugMode) {
      debugPrint('dynamic_color: Dynamic color not detected on this device.');
    }
    GStorage.setting.put(SettingBoxKey.dynamicColor, false);
    return null;
  }
}
