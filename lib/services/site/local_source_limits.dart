import 'dart:async' show Future, FutureOr;

import 'package:ds_player/models/t4/t4.dart' show T4Site;
import 'package:ds_player/utils/storage_pref.dart';

/// 本地源限速（2026-10-17 用户拍板）：把 dr2/dr3/cat（qjs 引擎）与 py 引擎
/// 的「方法级接口超时」统一为一套口径，三档由设置页「本地源限速」切换：
///
/// - [LocalSourceLimit.perf] 性能优先（默认）：读方法 15s / play·init 20s /
///   action·proxy 60s——坏源快速失败，整体响应优先；
/// - [LocalSourceLimit.normal] 常规限制：全部接口 60s（宽容，慢站/慢设备友好）；
/// - [LocalSourceLimit.unlimited] 无限制：不设超时，等源自然运行完
///   （注意：源卡死时会一直等待）。
///
/// 原实现三处写死且口径不一（py 读 10/play 15/其它 30、dr3 读 10/
/// init·play 15/action 60/其它 30、qjs 60 一刀切），本类为唯一事实源。
/// 网关转发（local_gateway）不再包外层超时——上限一律由本表经各引擎
/// 客户端裁决。「引擎冷建/源装载」（qjs spawn、dr3 load、py ensureReady）
/// 不走本表：那是冷路径基础设施，各自独立上限。
enum LocalSourceLimit { perf, normal, unlimited }

abstract final class LocalSourceLimits {
  /// 读方法集合（与各引擎 T4 六方法对齐：home/homeVod/category/search/detail）
  static const readMethods = {
    'home',
    'homeVod',
    'category',
    'search',
    'detail',
  };

  /// 注入覆盖（:qjs 引擎进程无 Hive/Pref——宿主随每次 call/proxy 消息注入；
  /// 测试亦用；null = 读宿主 Pref）
  static LocalSourceLimit? injectLimit;

  static LocalSourceLimit get current {
    final injected = injectLimit;
    if (injected != null) return injected;
    try {
      final i = Pref.localSourceLimit;
      if (i < 0) return LocalSourceLimit.perf;
      if (i >= LocalSourceLimit.values.length) {
        return LocalSourceLimit.values.last;
      }
      return LocalSourceLimit.values[i];
    } catch (_) {
      // :qjs 引擎进程无 Hive（Pref.setting 未初始化，直读抛
      // LateInitializationError）且宿主尚未注入时的兜底——按默认档处理，
      // 不把整条源调用链炸掉
      return LocalSourceLimit.perf;
    }
  }

  /// 方法级超时；null = 无限制（调用方不包 .timeout）
  static Duration? timeoutOf(String method) {
    switch (current) {
      case LocalSourceLimit.unlimited:
        return null;
      case LocalSourceLimit.normal:
        return const Duration(seconds: 60);
      case LocalSourceLimit.perf:
        if (readMethods.contains(method)) return const Duration(seconds: 15);
        // 播放与源初始化（沿 dr3 init 与 play 同档的历史口径）
        if (method == 'play' || method == 'init') {
          return const Duration(seconds: 20);
        }
        // action / proxy / 其它
        return const Duration(seconds: 60);
    }
  }

  /// 引擎冷建（qjs spawn+init）上限：性能/常规档恒 60s（模拟器 x86_64
  /// 转译 arm64 so 冷 spawn 实测 40s+，缩了会误杀首启；真机 ~3s 无感）；
  /// 无限制档 = null（等自然完成）。
  static Duration? get spawnLimit => current == LocalSourceLimit.unlimited
      ? null
      : const Duration(seconds: 60);

  /// 首次调用（源尚未装载：模块 import + Spider 实例化 + init）上限：
  /// 性能档 45s / 常规 60s / 无限制 null。**冷启动不能套读接口档**
  /// （2026-10-17 切源体验修）：单解释器下新源 import 可能被其它源慢任务
  /// 拖慢，15s 读档会误杀并打上「繁忙」，用户被迫等提示才敢重试。
  static Duration? get coldStartLimit => switch (current) {
        LocalSourceLimit.unlimited => null,
        LocalSourceLimit.normal => const Duration(seconds: 60),
        LocalSourceLimit.perf => const Duration(seconds: 45),
      };

  /// 源装载（dr3 loadSource）上限：性能档沿历史 30s、常规档 60s、无限制档
  /// null——与 [spawnLimit] 同属冷路径，不随方法档缩。
  static Duration? get loadLimit => switch (current) {
        LocalSourceLimit.unlimited => null,
        LocalSourceLimit.normal => const Duration(seconds: 60),
        LocalSourceLimit.perf => const Duration(seconds: 30),
      };

  /// 带档位限时的等待（unlimited 直接 await 原 future，不包 .timeout）
  /// [limitOverride]：显式上限（如冷启动冷路径用 [coldStartLimit]）；
  /// 传了就以它为准（仍需尊重「无限制」档——null 视为不限，由调用方
  /// 自己决定是否传）
  static Future<T> run<T>(
    Future<T> future,
    String method, {
    FutureOr<T> Function()? onTimeout,
    Duration? limitOverride,
  }) {
    final limit = limitOverride ?? timeoutOf(method);
    if (limit == null) return future;
    return future.timeout(limit, onTimeout: onTimeout);
  }

  // ===== 站点级：本地引擎适用档位，HTTP 源按调用方语境 =====

  /// 是否走本地引擎的源（py / qjs(dr2·cat) / drpy3）。
  /// 档位表只辖它们；t4/cms 等 HTTP 源的超时在 HTTP 层
  /// （`Pref.requestTimeout`），不归本表管。
  static bool isLocalEngineSite(T4Site site) =>
      site.isPy || site.isQjs || site.isDrpy3 || site.isJar; // km fork：jar 首调要下载+init，走引擎档位

  /// 站点级超时：
  /// - 本地引擎源 → 档位表 [timeoutOf]；
  /// - 其它源 → [httpFallback]（调用方原有的 HTTP 口径）。
  /// [unlimitedCap]：「无限制」档下的兜底上限——批量/后台链必须有结束点
  /// （一个卡死源不能拖死整批检测/整轮下载）；传 null = 真无限。
  static Duration? timeoutForSite(
    T4Site site,
    String method, {
    Duration? httpFallback,
    Duration? unlimitedCap,
  }) {
    if (!isLocalEngineSite(site)) return httpFallback;
    return timeoutOf(method) ?? unlimitedCap;
  }

  /// [timeoutForSite] 的等待版：duration 为 null 时直接 await 原 future。
  static Future<T> runForSite<T>(
    T4Site site,
    Future<T> future,
    String method, {
    Duration? httpFallback,
    Duration? unlimitedCap,
    FutureOr<T> Function()? onTimeout,
  }) {
    final limit = timeoutForSite(
      site,
      method,
      httpFallback: httpFallback,
      unlimitedCap: unlimitedCap,
    );
    if (limit == null) return future;
    return future.timeout(limit, onTimeout: onTimeout);
  }
}
