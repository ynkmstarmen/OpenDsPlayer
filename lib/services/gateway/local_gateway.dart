import 'dart:async';
import 'package:ds_player/km/km_jar.dart'; // km fork
import 'package:ds_player/services/gateway/media_proxy_isolate.dart';
import 'dart:convert' show base64Url, jsonEncode;
import 'dart:io';

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/binary_plugin/binary_plugin_manager.dart';
import 'package:ds_player/services/binary_plugin/service_manager.dart';
import 'package:ds_player/services/drpy3/drpy3_spider_client.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/py_plugin/py_spider_client.dart';
import 'package:ds_player/services/infra/port_reaper.dart';
import 'package:ds_player/services/gateway/agent_gateway.dart';
import 'package:ds_player/services/gateway/fixad_m3u8.dart';
import 'package:ds_player/services/gateway/gateway_home.dart';
import 'package:ds_player/services/gateway/t4_export.dart';
import 'package:flutter/widgets.dart' show FocusManager;
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/services/gateway/mcp_server.dart';
import 'package:ds_player/services/gateway/push_router.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';
import 'package:ds_player/services/qjs_plugin/qjs_engine_ipc.dart';
import 'package:ds_player/services/qjs_plugin/qjs_runner_pool.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

/// 本地网关（docs/infra/LOCAL-PROXY-MCP-DESIGN.md）。
///
/// app 启动时在 0.0.0.0:9978 起尝试绑定，被占用自动顺延（上限 9998）。
/// 一个 HttpServer 承载全部路由；一期实现 G1/G2：
/// - `/api/<key>/`：siteKey 唯一路由键（路径段），QJS 源转发 worker
///   isolate `proxyLocal`（2026-09-15 路由收敛：/proxy/ 旧形态删除）；
///   py/T4 源按文档分阶段（501 引导）。
/// mediaProxy P1 / MCP（G4/G5）按文档排期另行实施。
/// drpy3 段解密缓存（gateway 进程级）：wasm 解密 25-50s/段（QJS 引擎
/// wasm 解释执行天花板），播放器读超时重连 + 网关并发去重都依赖命中。
/// key = siteKey|段url。**字节预算 LRU（PERF B0-5）**：value 的 content
/// 已预解码为字节（省 base64 ×1.33 内存，命中零解码直写响应）；总预算
/// 48MB 按访问序淘汰（LinkedHashMap 命中重插），替代旧 48 段 FIFO——
/// 旧形态稳态驻留可达 ~172MB 且热段先被挤掉。
final _drpy3SegCache = <String, List>{};
final _drpy3SegInflight = <String, Future<List?>>{};
int _drpy3SegCacheBytes = 0;
const int _drpy3SegCacheMaxBytes = 48 << 20;

// 预解码失败的 String 条目按字符数估算（base64 ≈ 原体积），否则零字节
// 条目永不参与字节淘汰可无界累积
int _segBodyBytes(List v) {
  if (v.length <= 2) return 0;
  final b = v[2];
  if (b is List<int>) return b.length;
  if (b is String) return b.length;
  return 0;
}

void _drpy3SegCachePut(String key, List value) {
  // 命中重插也走这里（刷新 LRU 位）：remove 时先归还旧条目字节，否则
  // 同一段每命中一次计数膨胀一遍，~18 次命中即伪超限把缓存自毁清空
  //（2026-09-23 回归审查实锤）
  final old = _drpy3SegCache.remove(key);
  if (old != null) _drpy3SegCacheBytes -= _segBodyBytes(old);
  _drpy3SegCache[key] = value;
  _drpy3SegCacheBytes += _segBodyBytes(value);
  while (_drpy3SegCacheBytes > _drpy3SegCacheMaxBytes && _drpy3SegCache.isNotEmpty) {
    final oldest = _drpy3SegCache.remove(_drpy3SegCache.keys.first)!;
    _drpy3SegCacheBytes -= _segBodyBytes(oldest);
  }
}

/// 清空段缓存（换片/换源/停播调用——旧段的解密产物对新片无意义）
void clearDrpy3SegCache() {
  _drpy3SegCache.clear();
  _drpy3SegCacheBytes = 0;
}

/// py localProxy 大载荷槽文件通道（PERF A1）：py 端 >=64KB 的 proxy 体
/// 直写本目录并回 `file://` 引用（toBytes=4），网关流式 pipe 后删除——
/// 消除 base64 双向编解码与 Binder ×1.33 膨胀；经 envFor 的 slotDir 字段
/// 协商，旧插件/旧本体组合自动回落 base64 旧路径。
abstract final class PyProxySlot {
  /// 槽目录（Android = sdcard 公共区；桌面 = appSupport 同构
  /// dsplayer/cache/py_slot，PC-PLUGIN-DESIGN §4.8，LocalGateway.start
  /// 初始化后覆写）。桌面默认 ''：网关未启动时 envFor 注入空串，py 端
  /// 恒走 base64 旧路径（空串语义 = 能力未协商；PC-PY-EXEC-DESIGN §5.5-6）
  static String dir = Platform.isAndroid
      ? '/storage/emulated/0/dsplayer/cache/py_slot'
      : '';

  /// 启动清扫（崩溃残留的槽文件无主，直接整目录重建）
  static Future<void> sweep() async {
    try {
      final d = Directory(dir);
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {}
  }
}

class LocalGateway {
  LocalGateway._();
  static final LocalGateway instance = LocalGateway._();

  static const basePort = 9978;
  static const maxPort = 9998;

  HttpServer? _server;
  int? get port => _server?.port;
  bool get running => _server != null;

  Future<void> start() async {
    if (_server != null) return;
    // 桌面根初始化（PC-PLUGIN-DESIGN §4.8）：/file 闸门根、py 槽、gw 日志
    // 全部落 appSupport/dsplayer 同构树（Android 恒 sdcard 零变化）。
    // 必须先于 sweep 与 listen——请求处理只能发生在根就位之后
    await _initDesktopRoots();
    // py 大载荷槽残留清扫（PERF A1）：崩溃遗留的槽文件无主，重建目录
    unawaited(PyProxySlot.sweep());
    // 上限唯一表达在 maxPort（曾笔误 9798 与循环硬编码 21 各说各话——
    // 实际行为一直是 9978..9998，常量错值只污染全败日志文案）
    for (var p = basePort; p <= maxPort; p++) {
      try {
        final server = await HttpServer.bind(InternetAddress.anyIPv4, p);
        // 新令牌随网关启动生成（见 LocalGatewayPort.gatewayToken 说明）
        LocalGatewayPort.rotateGatewayToken();
        LocalGatewayPort.value = p;
        LocalGatewayPort.onPortChanged?.call(p);
        _server = server;
        gwLog('[gateway] listening on 0.0.0.0:$p');
        server.listen(_handle, onError: (Object e) {
          gwLog('[gateway] session error: $e');
        });
        break;
      } on SocketException catch (e) {
        gwLog('[gateway] port $p busy: ${e.osError?.errorCode} '
            '${e.osError?.message ?? e.message}');
      } catch (e) {
        gwLog('[gateway] bind error: $e');
        break;
      }
    }
    if (_server == null) {
      gwLog('[gateway] no port available ($basePort..$maxPort)');
    }
    // 启动自愈（2026-09-27 端口对账加固）：先完成服务 pid 复验收养
    //（keepAlive 孤儿收养为运行中——必须先于对账，否则被当异常占用误杀），
    // 再对全部配置端口做一轮孤儿对账清杀（兜 pid 文件缺失的漏网残留），
    // 防自启动撞「端口已被占用」。完成后才拉起 autoStart 钩子。
    unawaited(() async {
      await ServiceManager.ensureLoaded();
      final ports = [
        ...await BinaryPluginManager.configuredPorts(),
        ...ServiceManager.configuredPorts(),
      ];
      final r = await PortReaper.reap(ports);
      if (r.hasKilled || r.stuck.isNotEmpty) {
        gwLog('[gateway] 端口对账自愈：$r${r.stuck.isEmpty ? '' : ' · ${r.stuck.join(" / ")}'}');
      }
      // binary 插件自动运行钩子（docs/plugin/BINARY-PLUGIN-DESIGN.md §4.2）：遍历
      // autoStart 且启用的插件依次 start，失败 toast + 徽标，不阻塞网关
      unawaited(BinaryPluginManager.autoStartAll());
      // 用户服务自启动钩子（docs/plugin/SERVICES-DESIGN.md §四）：autoStart
      // 服务逐个拉起，失败不阻塞
      unawaited(ServiceManager.autoStartAll());
    }());
  }

  /// 桌面根初始化（PC-PLUGIN-DESIGN §4.8）：fileProxyRoot 收窄为
  /// `<appSupport>/dsplayer/`（与 Android sdcard/dsplayer 同构语义——网关
  /// 绑 anyIPv4，/file 是局域网可达面，开 `/` 等于全盘文件对局域网裸奔，
  /// **禁止**）；PyProxySlot 与 gw 日志同根。§4.7 的 spider 目录都在该根
  /// 下，file:// 源加载自洽。
  static Future<void> _initDesktopRoots() async {
    if (!Platform.isAndroid && Platform.isWindows) {
      try {
        final support = await getApplicationSupportDirectory();
        final root = '${support.path}/sdcard/dsplayer';
        fileProxyRoot = '$root/';
        PyProxySlot.dir = '$root/cache/py_slot';
        _gwLogPath = '$root/gw_debug.log';
      } catch (e) {
        // 根解析失败：保持默认（桌面写 sdcard 恒失败，/file 闸门恒 403
        // = 安全侧失效），留痕排障
        debugPrint('[gateway] desktop roots init failed: $e');
      }
    }
  }

  /// 临时诊断：直接落盘文件日志（debugPrint 在部分场景不可靠）。
  /// 路径由 start 侧初始化（Android sdcard / 桌面 appSupport，§4.8）；
  /// 桌面早期调用（根未就位）写 sdcard 恒失败静默，无副作用
  static String _gwLogPath = '/sdcard/dsplayer/gw_debug.log';

  void gwLog(String m) {
    debugPrint(m);
    try {
      File(_gwLogPath).writeAsStringSync('$m\n', mode: FileMode.append);
    } catch (_) {}
  }

  Future<void> stop() async {
    _server?.close(force: true);
    MediaProxyIsolate.shutdown();
    _server = null;
    LocalGatewayPort.gatewayToken = null;
    LocalGatewayPort.value = null;
    LocalGatewayPort.onPortChanged?.call(null);
    // binary 插件随网关退出统一 stop（设计 §4.2）；服务仅停非 keepAlive
    //（常驻服务按 SERVICES-DESIGN §四 存活，下次打开 PID 复验）
    await BinaryPluginManager.stopAll();
    await ServiceManager.stopAll(includeKeepAlive: false);
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final path = req.uri.path;
      // ---- 浏览器侧防护（2026-10-21 外部安全评估 H-03 折中方案）----
      //
      // 网关必须绑 0.0.0.0（投屏 / MCP / 局域网代理都是产品功能，用户拍板
      // 保留），且 /t4.json、/mediaProxy、/api/*/proxy、/file 按设计对
      // 局域网免鉴权。真实威胁不是「局域网里的人手动访问」，而是：
      // **局域网/同一设备上任何人打开一个恶意网页**，页面里的 JS 就能
      // fetch 这些端点——读走源配置（含 pwd）、把设备当开放代理/SSRF 跳板。
      //
      // 判据：浏览器发起的跨源请求**必带 Origin**（同源导航/原生播放器/
      // curl/Exo/MPV 都不带）。所以：
      // - 无 Origin → 放行（原生客户端、局域网播放器、curl 全部不受影响）
      // - Origin 与请求 Host 同源 → 放行（网关自己的首页/遥控页要 POST
      //   /remote/key，不能被误伤）
      // - Origin 不同源或为 "null"（file:// 页面）→ 403
      //
      // 这挡不住「知道地址的人直接 curl」，那属于「同网段可信」的产品
      // 前提；但它挡住了成本最低、最可能被触发的浏览器路径。
      // ① 页面能力令牌优先：应用内 WebView 里的源页面会直接请求
      //    /webResource、/mediaProxy（带源站 Origin），若不先认令牌，
      //    这些**正常业务请求**会被下面的跨源防护误杀 → Web 源播放全挂。
      final trustedByToken =
          LocalGatewayPort.isTrustedToken(req.uri.queryParameters['_gwTok']);
      if (!trustedByToken && !_originAllowed(req)) {
        gwLog('[gateway] blocked cross-origin request: ${req.uri.path} '
            'origin=${req.headers.value('origin')}');
        _text(req, 403, 'cross-origin request blocked');
        return;
      }
      // 每 IP 限流（防脚本刷爆网关/带宽；正常播放的并发远低于此值）
      final ip = req.connectionInfo?.remoteAddress.address ?? 'unknown';
      if (!_allowRequest(ip)) {
        _text(req, 429, 'too many requests');
        return;
      }
      if (path == '/' || path == '/index.html') {
        // 网关首页（GATEWAY-HOME-DESIGN）：门户页
        req.response.headers.set(
            HttpHeaders.contentTypeHeader, 'text/html; charset=utf-8');
        req.response.write(await GatewayHome.render());
      } else if (path.startsWith('/remote/key/')) {
        // 网页遥控器按键（GATEWAY-HOME-DESIGN §九）：合成 KeyEvent，
        // 受 mcpControlEnabled 门控（局域网控制面总闸）
        final code = int.tryParse(path.substring('/remote/key/'.length)) ?? 0;
        if (!Pref.mcpControlEnabled) {
          req.response.statusCode = 403;
          req.response.write('remote control disabled');
        } else if (code <= 0) {
          req.response.statusCode = 400;
          req.response.write('bad key code');
        } else {
          final ok = await GatewayHome.dispatchKey(code);
          final pf = FocusManager.instance.primaryFocus;
          final desc = pf == null
              ? 'null'
              : '${pf.debugLabel ?? pf.hashCode}|children=${pf.children.length}';
          req.response.headers.set(
              HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
          req.response.write('{"ok":$ok,"focus":"$desc"}');
        }
      } else if (AgentGateway.matches(path)) {
        await AgentGateway.handle(req);
      } else if (PushRouter.matches(path)) {
        // 手机推送（docs/ui/TV-KEYBOARD-PUSH-DESIGN.md §5.3）：
        // /push 面板页 + /action 推送协议（FongMi 同名同参）
        await PushRouter.handle(req);
      } else if (path == '/t4.json' || path.startsWith('/t4/')) {
        // 壳转 T4 服务（SHELL-TO-T4-DESIGN）：配置动态生成 + 协议翻译端点。
        // siteKey 取路径段（pathSegments 已 percent 解码，与 /api 同款）
        final segs = req.uri.pathSegments;
        if (path == '/t4.json') {
          await T4Export.handleConfig(req);
        } else if (segs.length >= 2 && segs.first == 't4' && segs[1].isNotEmpty) {
          await T4Export.handleSite(req, segs[1]);
        } else {
          _text(req, 400, 'bad t4 path');
        }
      } else if (path == '/api' || path.startsWith('/api/')) {
        await _handleProxy(req);
      } else if (path == '/proxy') {
        // km fork：jar 爬虫自拼的 TVBox 代理地址（不带 siteKey）。do=ck 是爬虫探网关端口
        final q = req.uri.queryParameters;
        final jarSite = KmJarClient.lastSite;
        if (q['do'] == 'ck') {
          _text(req, 200, 'ok');
        } else if (jarSite == null) {
          _text(req, 404, 'no jar site');
        } else {
          await _writeProxyResult(req, await _callJarProxy(req, jarSite));
        }
      } else if (path == '/file' || path.startsWith('/file/')) {
        await serveFile(req);
      } else if (path == '/mediaProxy' || path == '/webResource') {
        // /webResource = mediaProxy 别名（Web 源设计 §14.3）：fm.res 的探测
        // 语义由标杆源 gwUrl 的 `indexOf('/webResource')` 驱动，两路径
        // 同后端（302 转发 isolate），query 同构（url/headers/thread）
        await _handleMediaProxy(req);
      } else if (path == '/fixad') {
        // m3u8 智能去广告（FIXAD-M3U8-DESIGN）：qjs 清洗清单，
        // 失败一律 302 mediaProxy 透传——去广告永不阻断播放
        await FixAdService.instance.handle(req);
      } else if (path == '/mcp') {
        await McpServer.instance.handle(req);
      } else if (path.startsWith('/agent/doc/')) {
        await _handleAgentDoc(req);
      } else if (path == '/ping') {
        _text(req, 200, 'dsplayer gateway');
      } else {
        _text(req, 404, 'not found');
      }
    } catch (e, st) {
      final stHead = st.toString().split('\n').take(5).join(' ~ ');
      debugPrint('[gateway] handle error: $e\n$stHead');
      _text(req, 500, 'gateway error: $e | $stHead');
    } finally {
      await req.response.close();
    }
  }

  // ============ /agent/doc：内置开发文档（Agent 知识检索通道） ============

  /// 白名单：短名 → rootBundle 资产。只读、无敏感数据；Agent 的 run_script
  /// 按 system_prompt 指引用 req 拉全文（写 dr3 源等任务）。
  static const _agentDocs = <String, String>{
    'drpy3': 'assets/agent/drpy3-源写作指南.md',
    'proxy': 'assets/agent/源本地代理指南.md',
  };

  Future<void> _handleAgentDoc(HttpRequest req) async {
    final name = req.uri.path.substring('/agent/doc/'.length);
    final asset = _agentDocs[name];
    if (asset == null) {
      _text(req, 404, 'unknown doc: $name (available: ${_agentDocs.keys.join(", ")})');
      return;
    }
    req.response.headers.set(
        HttpHeaders.contentTypeHeader, 'text/markdown; charset=utf-8');
    req.response.write(await rootBundle.loadString(asset));
  }

  // ============ /file：本地文件代理（FILE-PROXY-DESIGN §五） ============

  /// 前缀闸门根（Android 生产恒 '/storage/emulated/0/'；桌面由 start 侧
  /// _initDesktopRoots 收窄为 `<appSupport>/dsplayer/`（§4.8）；测试主机
  /// 单测临时指向临时目录后还原，生产代码不得改动）
  static String fileProxyRoot = '/storage/emulated/0/';

  /// /file 前缀闸门比较（PC-PLUGIN-DESIGN §4.8）：归一分隔符（\↔/，桌面
  /// root 是 Windows 真实路径而请求 path 恒 URL 形态）与盘符形态（真实
  /// 路径 `C:\…` 无前导 / / URL `​/C:/…` 有前导 /，统一归一到 `/c:/…`），
  /// 再整串小写比较（Windows 全段大小写不敏感——只归一盘符段会把用户
  /// 目录等中段的大写形态路径误拒 403，2026-10-10 评审实锤）。Android
  /// 路径无反斜杠无盘符且 sdcard 根恒小写，归一恒等价原 startsWith
  static bool _allowedByRoot(String path) {
    String norm(String p) {
      var s = p.replaceAll('\\', '/');
      if (s.length >= 3 && s[0] == '/' && s[2] == ':') {
        s = '/${s[1].toLowerCase()}${s.substring(2)}';
      } else if (s.length >= 2 && s[1] == ':') {
        s = '/${s[0].toLowerCase()}${s.substring(1)}';
      }
      return s.toLowerCase();
    }

    return norm(path).startsWith(norm(fileProxyRoot));
  }

  /// `GET/HEAD /file/<绝对路径>` → 流式回文件。路径段形态（非 query）是
  /// 硬设计：qjs 模块解析对相对名做 `Uri.resolve`，query 形态会丢路径段。
  /// public static：单测直挂裸 HttpServer 验证，不经网关全家桶。
  static Future<void> serveFile(HttpRequest req) async {
    if (req.method != 'GET' && req.method != 'HEAD') {
      req.response.statusCode = 405;
      return;
    }
    // 路径还原 + 归一（pathSegments 已 percent 解码；栈式消解 .. . 防穿越）
    final segs = req.uri.pathSegments;
    final parts = <String>[];
    for (final s in segs.skip(1)) {
      if (s == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else if (s.isEmpty || s == '.') {
        continue;
      } else {
        parts.add(s);
      }
    }
    final path = '/${parts.join('/')}';
    // 前缀闸门（硬约束）：网关绑 anyIPv4，/file 是局域网可达面——只放行
    // 公共区根内路径（Android = sdcard 公共区 = 任何有存储权限 app 本来
    // 就可读的区域；桌面 = appSupport/dsplayer 收窄同构，其余一律 403；
    // 比较归一分隔符与盘符大小写见 _allowedByRoot）
    if (!_allowedByRoot(path)) {
      req.response.statusCode = 403;
      return;
    }
    // Windows 测试主机兼容：/C:/… 盘符形态剥前导斜杠（Android 生产路径不命中）
    final fsPath =
        RegExp(r'^/[A-Za-z]:').hasMatch(path) ? path.substring(1) : path;
    // typeSync 一次判形：目录 403、非文件（不存在/符号异常）404——
    // File.existsSync 对目录返回 false，先判 exists 会把目录误报 404
    final kind = FileSystemEntity.typeSync(fsPath);
    if (kind == FileSystemEntityType.directory) {
      req.response.statusCode = 403; // 目录不给
      return;
    }
    if (kind != FileSystemEntityType.file) {
      req.response.statusCode = 404;
      return;
    }
    final len = File(fsPath).lengthSync();
    final res = req.response
      ..statusCode = 200
      // 按后缀识别（D5 修订）：文本/图片/音视频浏览器直开可预览，
      // 未知回退 octet-stream；既有消费方均不依赖具体值（见 _contentTypeOf）
      ..headers.set(HttpHeaders.contentTypeHeader, _contentTypeOf(fsPath))
      ..headers.set(HttpHeaders.contentLengthHeader, len);
    if (req.method == 'HEAD') return;
    try {
      await File(fsPath).openRead().pipe(res);
    } catch (e) {
      debugPrint('[gateway] file pipe failed: $e');
    }
  }

  /// 后缀 → Content-Type（FILE-PROXY D5 修订，2026-09-26 用户需求：浏览器
  /// 直开 /file 即预览而非弹下载）。文本类附 charset=utf-8（sdcard 文件
  /// 绝大多数 utf-8；GBK 文本会乱码但那是显示问题，仍是页面渲染）。
  /// 既有消费方零影响：py 取原始字节、CMS `decodeBytes` 对带 charset 头
  /// 走 utf8 codec、icon/引擎按魔数或 utf8，均不依赖具体值。
  static String _contentTypeOf(String path) {
    final dot = path.lastIndexOf('.');
    final ext = dot < 0 ? '' : path.substring(dot + 1).toLowerCase();
    const utf8 = 'charset=utf-8';
    return switch (ext) {
      'json' => 'application/json; $utf8',
      'txt' || 'log' || 'md' || 'py' || 'm3u8' || 'm3u' =>
        'text/plain; $utf8',
      'js' || 'mjs' => 'text/javascript; $utf8',
      'css' => 'text/css; $utf8',
      'xml' => 'text/xml; $utf8',
      'html' || 'htm' => 'text/html; $utf8',
      'svg' => 'image/svg+xml; $utf8',
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'bmp' => 'image/bmp',
      'mp4' => 'video/mp4',
      'webm' => 'video/webm',
      'mp3' => 'audio/mpeg',
      'm4a' => 'audio/mp4',
      // Web data: 落盘的 DASH 清单经 /file 分发（Web 源设计 §14.3）——真后缀
      // 触发内核格式探测（exo_kernel._formatHintOf 的 DASH 提示）
      'mpd' => 'application/dash+xml',
      _ => 'application/octet-stream',
    };
  }

  // ============ /proxy ============

  Future<void> _handleProxy(HttpRequest req) async {
    // siteKey 解析：路径 /api/<key>/...（getProxy() 产出 URL 不带 siteKey，
    // 路由信息由 base 内嵌路径携带）。
    // query siteKey 兜底（非空才生效）：影图系 py 源会从注入地址提取
    // siteKey 后写死影图壳模板（http://127.0.0.1:<port>/proxy?do=py&siteKey=
    // <key>&url=...）自拼代理 URL——前缀不是 /api，只有 query 可路由。
    // 路径段优先：源追加的 siteKey= 透传字段（如哔哩哔哩.py 的
    // hipy_py_哔哩哔哩）永不覆盖路径真 key；query 空值不兜底（快速失败）。
    var siteKey = '';
    final segs = req.uri.pathSegments;
    if (segs.length >= 2 && segs.first == 'api') {
      // pathSegments 已做 percent 解码，直接用（二次解码会误伤原文 % 序列）
      siteKey = segs[1];
    }
    if (siteKey.isEmpty) {
      final q = req.uri.queryParameters['siteKey'] ?? '';
      if (q.isNotEmpty) siteKey = q;
    }
    if (siteKey.isEmpty) {
      return _text(req, 400, 'missing siteKey');
    }

    final site = SiteController.to.byKey(siteKey);
    if (site == null) return _text(req, 404, 'site not found: $siteKey');

    if (site.isQjs) {
      final result = await _callQjsProxy(req, site);
      await _writeProxyResult(req, result);
    } else if (site.isPy) {
      final result = await _callPyProxy(req, site);
      await _writeProxyResult(req, result);
    } else if (site.isJar) {
      await _writeProxyResult(req, await _callJarProxy(req, site));
    } else if (site.isDrpy3) {
      // drpy3 源代理：引擎内源 proxy 钩子（五元组，如央视频 wasm 解密链路）
      final segUrl = req.uri.queryParameters['url'] ?? '';
      final cacheKey = '$siteKey|$segUrl';
      // 段解密缓存 + inflight 去重（2026-09-14）：wasm 解密 25-50s/段而播放器
      // 读超时 ~5s 断开重连——不缓存则重试各自从头解密（引擎串行队列堆积 +
      // CPU 空烧），命中后重试零成本，首个解密完成后播放器即可拿到段
      final cached = _drpy3SegCache[cacheKey];
      if (cached != null) {
        debugPrint('[gateway] drpy3 proxy cache hit: $siteKey seg=${segUrl.length > 48 ? segUrl.substring(segUrl.length - 48) : segUrl}');
        _drpy3SegCachePut(cacheKey, cached); // 命中重插刷新 LRU
        await _writeProxyResult(req, cached);
        return;
      }
      final inflight = _drpy3SegInflight[cacheKey];
      if (inflight != null) {
        final result = await inflight;
        await _writeProxyResult(req, result);
        return;
      }
      debugPrint('[gateway] drpy3 proxy enter: $siteKey url=$segUrl');
      final task = () async {
        try {
          // 超时由内层 LocalSourceLimits 档位表裁决（2026-10-17 本地源限速：
          // 原 120s 外层会盖掉档位——无限制档被截断、性能档 proxy 60s 被放宽）
          final result =
              await Drpy3SpiderClient(site).proxyLocal(_proxyParams(req));
          debugPrint('[gateway] drpy3 proxy done: result=${result == null ? 'null' : 'len=${result.length} status=${result[0]}'}'
              '${result != null && result.length > 3 && result[3] is Map ? " timing=${(result[3] as Map)['X-Timing']}" : ''}');
          // 成功的解密产物入缓存（仅 TS/二进制段；m3u8 列表每次重写不缓存）。
          // content 预解码为字节（PERF B0-5）：缓存省 1.33× 内存、命中直写
          if (result != null && result.length >= 3 && result[0] == 200 && !segUrl.contains('.m3u8')) {
            final body = result[2];
            if (body is String && body.isNotEmpty) {
              try {
                final raw = body.replaceAll(RegExp(r'\s'), '');
                final payload = raw.contains('base64,') ? raw.split('base64,').last : raw;
                result[2] = base64Url.decode(base64Url.normalize(payload));
              } catch (_) {}
            }
            _drpy3SegCachePut(cacheKey, result);
          }
          return result;
        } catch (e) {
          debugPrint('[gateway] drpy3 proxy failed: $e');
          _text(req, 502, 'drpy3 proxy failed: $e');
          return null;
        }
      }();
      _drpy3SegInflight[cacheKey] = task;
      final result = await task;
      _drpy3SegInflight.remove(cacheKey);
      if (result != null) {
        await _writeProxyResult(req, result);
      }
    } else {
      // T4 源按文档恒 501（代理在 drpy-node 服务端）
      _text(req, 501, 'T4 源代理在服务端，请用 drpy-node /proxy/:module/*');
    }
  }

  /// 请求侧公共参数：全部 query + 能力注入（对齐 drpy-node api.js——
  /// __range 客户端 Range 头；__mediaProxy 流式出口基址，源拼 toBytes=2/3 用）
  Map<String, String> _proxyParams(HttpRequest req) => {
        ...req.uri.queryParameters,
        '__range': req.headers.value('range') ?? '',
        '__mediaProxy': _mediaProxyUrlFor(req),
      };

  String _requestHost(HttpRequest req) =>
      'http://${req.headers.value('host') ?? '127.0.0.1:${port ?? LocalGatewayPort.value ?? basePort}'}';

  /// 流式代理出口基址（取请求 Host 头拼，局域网设备可达）
  String _mediaProxyUrlFor(HttpRequest req) =>
      '${_requestHost(req)}/mediaProxy';

  /// QJS 源代理：转发 worker isolate 的 JsSpider.proxyLocal，返回四元组
  /// [status, contentType, body, headers?]（js_spider 双协议分流与 toBytes
  /// 解码在源内完成）。
  Future<List?> _callQjsProxy(HttpRequest req, T4Site site) async {
    try {
      final params = _proxyParams(req);
      // 超时由内层各通道的 LocalSourceLimits 档位表裁决（2026-10-17 本地源
      // 限速：原 30s 外层会盖掉档位——proxy 档 60s 被压到 30s）
      if (!QjsBackend.useIpc || QjsBackend.ipcUnavailable) {
        return await QjsRunnerPool.instance.proxyLocal(site, params);
      }
      try {
        return await QjsIpcSession.instance.proxyLocal(site, params);
      } on QjsIpcUnavailable catch (e) {
        QjsBackend.markIpcUnavailable('$e');
        return await QjsRunnerPool.instance.proxyLocal(site, params);
      }
    } catch (e) {
      debugPrint('[gateway] qjs proxy failed: $e');
      return null;
    }
  }

  /// km fork：jar 源代理（原生 Spider.proxy / Proxy.proxy / Init.proxyInvoke）
  Future<List?> _callJarProxy(HttpRequest req, T4Site site) async {
    try {
      return await KmJarClient(site).proxy(_proxyParams(req));
    } catch (e) {
      debugPrint('[gateway] jar proxy failed: $e');
      return null;
    }
  }

  /// py 源代理：经 AIDL call('proxy') 走插件内源方法，返回五元组
  /// [status, contentType, content, headers?, toBytes?]（对齐 drpy-node
  /// hipy 引擎）。env 与六方法共用 [PySourceStore.envFor]（统一事实源，
  /// instance key 同形；__range/__mediaProxy 走 params 注入，回流地址按
  /// 请求 Host 头拼保证局域网可达）。
  Future<List?> _callPyProxy(HttpRequest req, T4Site site) async {
    try {
      // 超时由内层 LocalSourceLimits 档位表裁决（2026-10-17 本地源限速：
      // 原 30s 外层会盖掉档位——proxy 档 60s 被压到 30s）
      return await PySpiderClient(site)
          .proxyRaw(_proxyParams(req), PySourceStore.envFor(site));
    } catch (e) {
      debugPrint('[gateway] py proxy failed: $e');
      return null;
    }
  }

  /// 统一回写：五元组/四元组 → HTTP 响应（toBytes 语义对齐 drpy-node
  /// api.js——1=base64 转字节；2/3=流代理 302 到 /mediaProxy；缺省=直接回写）。
  Future<void> _writeProxyResult(HttpRequest req, List? result) async {
    if (result == null || result.length < 3) {
      return _text(req, 502, 'source proxy returned nothing');
    }
    final status = (result[0] as num?)?.toInt() ?? 200;
    var contentType = result[1]?.toString() ?? 'application/octet-stream';
    var content = result[2];
    final headers = result.length > 3 && result[3] is Map
        ? (result[3] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final toBytes = result.length > 4 ? result[4] : null;

    if (toBytes == 1 && content is String && content.isNotEmpty) {
      // base64（或 dataURL）→ 字节
      final raw = content.replaceAll(RegExp(r'\s'), '');
      final payload = raw.contains('base64,') ? raw.split('base64,').last : raw;
      try {
        content = base64Url.decode(base64Url.normalize(payload));
      } catch (e) {
        debugPrint('[gateway] toBytes decode failed: $e');
      }
    } else if (toBytes == 4 &&
        content is String &&
        content.startsWith('file://')) {
      // 槽文件直传（PERF A1）：py 端大载荷落盘引用——流式回写零解码，
      // 内存峰值从「整段」降到 chunk 级，写完即删（py 端不复用产物）
      final f = File(content.substring('file://'.length));
      final res0 = req.response
        ..statusCode = status
        ..headers.set(HttpHeaders.contentTypeHeader, contentType);
      headers.forEach((k, v) {
        if (k.toString().toLowerCase() != 'content-type' && v != null) {
          res0.headers.set(k.toString(), v.toString());
        }
      });
      try {
        await f.openRead().pipe(res0);
      } catch (e) {
        debugPrint('[gateway] slot pipe failed: $e');
      } finally {
        try {
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
      return;
    } else if ((toBytes == 2 || toBytes == 3) &&
        content is String &&
        content.startsWith('http')) {
      // 流代理：content 为上游 URL → 302 到 /mediaProxy（内联 pipe 语义由
      // mediaProxy 承担；302 规避播放器不支持时的场景由 P2 内联化补齐）
      final upstreamHeaders = headers
          .map((k, v) => MapEntry(k.toString(), v.toString()));
      final range = req.headers.value('range');
      if (range != null) upstreamHeaders['Range'] = range;
      final redirectUrl = '/mediaProxy?url=${Uri.encodeComponent(content)}'
          '&headers=${Uri.encodeComponent(jsonEncode(upstreamHeaders))}'
          '&thread=1';
      req.response.redirect(Uri.parse(redirectUrl), status: 302);
      return;
    }

    final res = req.response
      ..statusCode = status
      ..headers.set(HttpHeaders.contentTypeHeader, contentType);
    headers.forEach((k, v) {
      if (k.toString().toLowerCase() != 'content-type' && v != null) {
        res.headers.set(k.toString(), v.toString());
      }
    });
    if (content is List<int>) {
      res.add(content);
    } else {
      res.write(content?.toString() ?? '');
    }
  }

  // ======== /mediaProxy：转发 isolate 一期（PERF-AUDIT B2-1） ========
  // 数据面整体搬独立 isolate（media_proxy_isolate.dart）：MB/s 级 chunk
  // 调度不再与 UI 帧竞争主 isolate。此处一律 302 到转发层自建 server
  // （127.0.0.1 动态端口，懒 spawn，崩溃自愈），播放器直连——本地回环
  // 一跳 <1ms/段可忽略。query 同构透传（url/headers/thread）。
  Future<void> _handleMediaProxy(HttpRequest req) async {
    try {
      final port = await MediaProxyIsolate.ensure();
      // 按请求 Host 头拼跳转地址（回归修复：写死 127.0.0.1 会让 LAN 客户端
      // 去连它自己的回环）。Host 头自带主网关端口（host:9978），须剥掉
      // 端口只留主机名再拼转发层端口
      final host = (req.headers.value('host') ?? '127.0.0.1').split(':').first;
      req.response.redirect(
        Uri.parse('http://$host:$port${req.uri}'),
        status: 302,
      );
    } catch (e) {
      debugPrint('[gateway] mediaProxy isolate unavailable: $e');
      _text(req, 502, 'mediaProxy isolate unavailable');
    }
  }

  /// 跨源请求判定（2026-10-21 H-03 折中方案，见 [_handle] 顶部说明）。
  ///
  /// 只针对**浏览器**：浏览器发起的跨源请求必带 Origin 头，而同源导航、
  /// dart:io 原生客户端、Exo/MPV、curl、局域网播放器**都不带**——所以
  /// 「带 Origin 且不同源」是「有页面在偷偷读网关」的可靠信号。
  ///
  /// 放行条件（任一）：
  /// 1. 无 Origin 头 → 原生/命令行，放行；
  /// 2. Origin 的 host:port 与请求 Host 相同 → 网关自己的页面，放行；
  /// 3. Origin 是回环地址且请求也来自回环 → 本机页面调试，放行。
  static bool _originAllowed(HttpRequest req) => isOriginAllowed(
        origin: req.headers.value('origin'),
        hostHeader: req.headers.value('host'),
        fromLoopback: req.connectionInfo?.remoteAddress.isLoopback ?? false,
      );

  /// 跨源判定的纯函数版本（测试可直接喂参数，不必构造 HttpRequest）。
  @visibleForTesting
  static bool isOriginAllowed({
    required String? origin,
    required String? hostHeader,
    required bool fromLoopback,
  }) {
    if (origin == null || origin.isEmpty) return true;
    // "null" = file:// / sandbox iframe —— 浏览器里最典型的攻击形态
    if (origin == 'null') return false;
    final o = Uri.tryParse(origin);
    if (o == null || !o.hasAuthority) return false;
    final reqHost = (hostHeader ?? '').split(':').first;
    if (reqHost.isEmpty) return false;
    if (o.host == reqHost) return true; // 同源（含网关自身页面）
    // 回环到回环（本机浏览器调试网关页）
    final toLoopback =
        o.host == '127.0.0.1' || o.host == 'localhost' || o.host == '::1';
    return fromLoopback && toLoopback;
  }

  // ---- 每 IP 限流（固定窗口，够用且零依赖）----
  static final Map<String, ({int count, DateTime window})> _rate = {};

  /// 网关请求限流：默认 600 次/分钟/IP。
  ///
  /// 定得比较宽——播放一个 m3u8 会连发几十上百个分片请求，限太死会打断
  /// 正常播放；目的是挡住「脚本刷爆带宽 / 扫端口」，不是精细配额。
  static const int _ratePerMinute = 600;

  static bool _allowRequest(String ip) {
    final now = DateTime.now();
    final e = _rate[ip];
    if (e == null || now.difference(e.window) >= const Duration(minutes: 1)) {
      _rate[ip] = (count: 1, window: now);
      // 防 map 无限增长（家庭网络 IP 数很少，超了就是有人在刷）
      if (_rate.length > 256) {
        _rate.removeWhere((_, v) => now.difference(v.window).inMinutes > 2);
      }
      return true;
    }
    final next = (count: e.count + 1, window: e.window);
    _rate[ip] = next;
    return next.count <= _ratePerMinute;
  }

  void _text(HttpRequest req, int status, String body) {
    req.response.statusCode = status;
    req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/plain; charset=utf-8');
    req.response.write(body);
  }
}

/// DebugAutomation dump 用的网关状态行。
abstract final class LocalGatewayDump {
  static String get line => LocalGateway.instance.running
      ? 'running:${LocalGateway.instance.port}'
      : 'stopped';
}
