import 'dart:async' show TimeoutException;
import 'dart:io' show Platform;

import 'package:collection/collection.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/drpy3/drpy3_service.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/binary_plugin/py_runtime.dart';
import 'package:ds_player/services/site/local_source_limits.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/t4_client.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/site_trash.dart' show siteCheckSafeKeyOf;
import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/storage_pref.dart';

/// 批量源检测引擎（docs/t4/SOURCE-CHECK-DESIGN.md）。
///
/// 四步链式（home→分类→详情→搜索，D1 全量模式）+ 三态评分（D2：miss≤1
/// healthy）+ 引擎未装特判（D3 not_supported）+ 占位数据过滤 + 分桶并发
/// 调度（D6：HTTP 桶可调并发 / 引擎桶恒串行）+ 停止与代际守卫。
/// 检测全程只读用户状态：每源独立 T4Client 实例，不碰 current/lastSiteKey/缓存。
///
/// 参考实现：drpy-node `apps/source-checker`（占位过滤/链式真实 ID）与
/// `drpy-node-admin` 的 `utils/sourceVerify.js`（三态评分/每步指标）。
abstract final class SiteVerdict {
  static const healthy = 'healthy';
  static const partial = 'partial';
  static const dead = 'dead';
  static const notSupported = 'not_supported';
  static const checking = 'checking';
  static const pending = 'pending';
}

/// 检测模式（D1）
enum SiteCheckMode { quick, full }

/// 检测范围（D9）：manual = manual_ 前缀；local = 其余 manualOrLocal；
/// online = 其余（siteCounts 同口径）
enum SiteCheckScope { all, online, manual, local }

/// 检测配置（并发/超时范围钳制在构造器，UI 滑杆越界自动收敛）
class SiteCheckOptions {
  final SiteCheckScope scope;
  final SiteCheckMode mode;
  final int concurrency; // HTTP 桶并发 1–32，默认 16（引擎桶恒 1 不受它管，D6）
  final int stepTimeoutSec; // 每步超时 3–30s，默认 10（D5）
  final String keyword; // 搜索词，默认「爱」（D10）
  final bool playCheck; // 播放验证（默认关；可测但不计分，D4）
  final int slowMs; // 慢速阈值 ms，默认 8000（仅角标不改判定）

  const SiteCheckOptions({
    this.scope = SiteCheckScope.all,
    this.mode = SiteCheckMode.full,
    this.concurrency = 16,
    this.stepTimeoutSec = 10,
    this.keyword = '爱',
    this.playCheck = false,
    this.slowMs = 8000,
  });

  Duration get stepTimeout => Duration(seconds: stepTimeoutSec);

  SiteCheckOptions copyWith({
    SiteCheckScope? scope,
    SiteCheckMode? mode,
    int? concurrency,
    int? stepTimeoutSec,
    String? keyword,
    bool? playCheck,
    int? slowMs,
  }) =>
      SiteCheckOptions(
        scope: scope ?? this.scope,
        mode: mode ?? this.mode,
        concurrency: (concurrency ?? this.concurrency).clamp(1, 32),
        stepTimeoutSec: (stepTimeoutSec ?? this.stepTimeoutSec).clamp(3, 30),
        keyword: keyword ?? this.keyword,
        playCheck: playCheck ?? this.playCheck,
        slowMs: slowMs ?? this.slowMs,
      );

  Map<String, Object?> toJson() => {
        'scope': scope.name,
        'mode': mode.name,
        'concurrency': concurrency,
        'stepTimeoutSec': stepTimeoutSec,
        'keyword': keyword,
        'playCheck': playCheck,
        'slowMs': slowMs,
      };

  static SiteCheckOptions fromJson(Map<dynamic, dynamic> m) {
    SiteCheckScope scopeOf(String? s) =>
        SiteCheckScope.values.firstWhereOrNull((e) => e.name == s) ??
            SiteCheckScope.all;
    SiteCheckMode modeOf(String? s) =>
        SiteCheckMode.values.firstWhereOrNull((e) => e.name == s) ??
            SiteCheckMode.full;
    return SiteCheckOptions(
      scope: scopeOf(m['scope']?.toString()),
      mode: modeOf(m['mode']?.toString()),
      concurrency: (m['concurrency'] as num?)?.toInt() ?? 16,
      stepTimeoutSec: (m['stepTimeoutSec'] as num?)?.toInt() ?? 10,
      keyword: m['keyword']?.toString() ?? '爱',
      playCheck: m['playCheck'] == true,
      slowMs: (m['slowMs'] as num?)?.toInt() ?? 8000,
    );
  }
}

/// 单步结果（§3.1）：ok/items/error/skipped/playable 全量记录
class SiteCheckStep {
  final String step; // home/category/detail/search/play
  final bool ok;
  final int costMs;
  final int items; // 条数（分类数/条目数/结果数）
  final String? error; // 超时(xxxms)/HTTP xxx/空数据/异常消息
  final String? skipped; // 跳过原因 / 附加标注（容错通过）
  final bool? playable; // detail 步附加：选集非空（不计分）

  const SiteCheckStep({
    required this.step,
    required this.ok,
    required this.costMs,
    this.items = 0,
    this.error,
    this.skipped,
    this.playable,
  });

  SiteCheckStep copyWith({int? costMs}) => SiteCheckStep(
        step: step,
        ok: ok,
        costMs: costMs ?? this.costMs,
        items: items,
        error: error,
        skipped: skipped,
        playable: playable,
      );

  Map<String, Object?> toJson() => {
        'step': step,
        'ok': ok,
        'costMs': costMs,
        'items': items,
        if (error != null) 'error': error,
        if (skipped != null) 'skipped': skipped,
        if (playable != null) 'playable': playable,
      };

  static SiteCheckStep fromJson(Map<dynamic, dynamic> m) => SiteCheckStep(
        step: m['step']?.toString() ?? '',
        ok: m['ok'] == true,
        costMs: (m['costMs'] as num?)?.toInt() ?? 0,
        items: (m['items'] as num?)?.toInt() ?? 0,
        error: m['error']?.toString(),
        skipped: m['skipped']?.toString(),
        playable: m['playable'] is bool ? m['playable'] as bool : null,
      );
}

/// 单源检测结果（§3.1）：报告按 siteKey 索引持久化；siteName/siteType 是
/// 展示快照（源已删后报告仍可读），恢复对账只认 siteKey
class SiteCheckResult {
  final String siteKey;
  final String siteName;
  final String siteType; // typeBadgeOf 快照（t4/cms0/cms1/py/qjs/dr3/dr2）
  final String verdict; // SiteVerdict 六态（checking/pending 仅运行态）
  final int okSteps;
  final int totalSteps;
  final int costMs; // 源级总耗时 = 全部步骤墙钟
  final bool slow; // 慢速角标（不改判定）
  final List<SiteCheckStep> steps;
  final int checkedAt; // ms epoch

  const SiteCheckResult({
    required this.siteKey,
    this.siteName = '',
    this.siteType = '',
    required this.verdict,
    required this.okSteps,
    required this.totalSteps,
    required this.costMs,
    this.slow = false,
    required this.steps,
    required this.checkedAt,
  });

  Map<String, Object?> toJson() => {
        'siteKey': siteKey,
        'siteName': siteName,
        'siteType': siteType,
        'verdict': verdict,
        'okSteps': okSteps,
        'totalSteps': totalSteps,
        'costMs': costMs,
        'slow': slow,
        'checkedAt': checkedAt,
        'steps': steps.map((s) => s.toJson()).toList(),
      };

  static SiteCheckResult fromJson(Map<dynamic, dynamic> m) => SiteCheckResult(
        siteKey: m['siteKey']?.toString() ?? '',
        siteName: m['siteName']?.toString() ?? '',
        siteType: m['siteType']?.toString() ?? '',
        verdict: m['verdict']?.toString() ?? SiteVerdict.pending,
        okSteps: (m['okSteps'] as num?)?.toInt() ?? 0,
        totalSteps: (m['totalSteps'] as num?)?.toInt() ?? 0,
        costMs: (m['costMs'] as num?)?.toInt() ?? 0,
        slow: m['slow'] == true,
        checkedAt: (m['checkedAt'] as num?)?.toInt() ?? 0,
        steps: (m['steps'] as List? ?? const [])
            .whereType<Map>()
            .map(SiteCheckStep.fromJson)
            .toList(),
      );
}

/// 一次完整批量检测的报告（setting box `siteCheckReport` 整表 JSON）
class SiteCheckReport {
  final int checkedAt;
  final SiteCheckOptions options;
  final List<SiteCheckResult> results;

  const SiteCheckReport({
    required this.checkedAt,
    required this.options,
    required this.results,
  });

  Map<String, SiteCheckResult> get byKey =>
      {for (final r in results) r.siteKey: r};

  Map<String, Object?> toJson() => {
        'checkedAt': checkedAt,
        'options': options.toJson(),
        'results': results.map((r) => r.toJson()).toList(),
      };

  static SiteCheckReport? fromJsonMap(Map<dynamic, dynamic> json) {
    return SiteCheckReport(
      checkedAt: (json['checkedAt'] as num?)?.toInt() ?? 0,
      options: json['options'] is Map
          ? SiteCheckOptions.fromJson(json['options'] as Map)
          : const SiteCheckOptions(),
      results: (json['results'] as List? ?? const [])
          .whereType<Map>()
          .map(SiteCheckResult.fromJson)
          .toList(),
    );
  }

  static SiteCheckReport? load() {
    final raw = GStorage.setting.get(SettingBoxKey.siteCheckReport);
    if (raw is! String || raw.isEmpty) return null;
    final json = JsonUtils.parseStrict(raw);
    if (json is! Map) return null;
    return fromJsonMap(json);
  }

  /// 整表覆盖保存（低危可再生数据，不进 siteBackup 三层防护，§3.1）
  void save() {
    GStorage.setting.put(
      SettingBoxKey.siteCheckReport,
      JsonUtils.encode(toJson()),
    );
  }  /// 清除报告（检测页 ⋮）
  static void clear() => GStorage.setting.delete(SettingBoxKey.siteCheckReport);
}

// ============ 纯函数区（单测直入，不碰 IO/GetX 实例） ============

/// 三态评分（D2 / §2.4）：miss = total - ok；miss≤1 → healthy；ok≥1 →
/// partial；否则 dead。**不照抄 drpy-node 的 ratio≥0.75**——3 步制
/// （searchable=0 源）2/3 = 0.67 会被误降级，miss≤1 口径下 4 步 3/4 与
/// 3 步 2/3 同线，与 D2「3 步制 ≥2 可用」一致。
String checkVerdictOf({required int okSteps, required int totalSteps}) {
  if (totalSteps <= 0 || okSteps <= 0) return SiteVerdict.dead;
  if (totalSteps - okSteps <= 1) return SiteVerdict.healthy;
  return SiteVerdict.partial;
}

/// trash 文件名 / UiActions id 安全化（§3.3）：白名单
/// [A-Za-z0-9_\-\u4e00-\u9fa5] 之外的字符全部替换为 _（唯一实现在
/// utils/site_trash.dart，此处转发保旧名可用）
String siteCheckSafeKey(String key) => siteCheckSafeKeyOf(key);

/// 占位数据过滤（防「假数据源」，移植 source-checker isValidData）：
/// vod_name == '无数据,防无限请求'（vod_id == 'no_data' 由 T4Vod.isValid 排除）
bool isPlaceholderVod(T4Vod v) => v.vodName == '无数据,防无限请求';

/// 分类/搜索/容错判非空：过滤占位与无效条目后看剩余
bool hasUsableVods(Iterable<T4Vod> list) =>
    list.where((v) => v.isValid && !isPlaceholderVod(v)).isNotEmpty;

/// 源类型徽标（UI + 报告快照共用单点）
String typeBadgeOf(T4Site s) {
  if (s.key.startsWith('dr2local_')) return 'dr2';
  switch (s.sourceType) {
    case 't4':
    case 'cms0':
    case 'cms1':
      return s.sourceType;
    case 'py-online':
    case 'py-local':
      return 'py';
    case 'qjs-online':
    case 'qjs-local':
      return 'qjs';
    case 'drpy3-online':
    case 'drpy3-local':
      return 'dr3';
  }
  return s.sourceType;
}

/// D9 范围分类：manual = manual_ 前缀；local = 其余 manualOrLocal；
/// online = 其余（与 siteCounts 减法口径一致）
bool scopeMatches(T4Site s, SiteCheckScope scope) {
  switch (scope) {
    case SiteCheckScope.all:
      return true;
    case SiteCheckScope.manual:
      return s.key.startsWith('manual_');
    case SiteCheckScope.local:
      return !s.key.startsWith('manual_') &&
          SiteController.isManualOrLocalSite(s);
    case SiteCheckScope.online:
      return !SiteController.isManualOrLocalSite(s);
  }
}

/// 分桶判定（D6）：py/qjs/drpy3（含 dr2local——sourceType 即 qjs-online）
/// 走引擎桶恒串行，其余（t4/cms）走 HTTP 桶
bool isEngineBucket(T4Site s) => s.isPy || s.isQjs || s.isDrpy3;

/// 引擎可用性前置（D3）：不可用返回用户可读原因（→ not_supported 秒回
/// 不烧超时），可用返回 null。qjs 系（qjs/dr3/dr2）同闸
/// `Drpy3Service.availability()`（Pref.qjsPluginEnabled + 插件装载态）；
/// py = 开关 + 插件安装态（不触发 bindService——检测是诊断动作，不拉起插件）
Future<String?> engineUnavailableReason(T4Site s) async {
  // platform channel 无内建超时：插件进程异常时 queryPyPlugin/
  // queryNativeLibDir 挂住会让整轮 run 永不收尾（静态 _checking 卡死，
  // 重进页面「开始」被守卫静默弹回，重启才恢复——2026-10-08 实锤）。
  // 探测超时按「可用」放行：后续步骤各有 stepTimeout 兜底，不误判 not_supported
  if (s.isPy) {
    // PC 已随 python-win worker 放开 py 源本地执行（PC-PY-EXEC-DESIGN
    // §5.7-1）：未装运行时给引导文案，已装走后续真实检测
    if (!Platform.isAndroid && !Platform.isWindows) {
      return 'Python 引擎（客户端）仅 Android/Windows';
    }
    if (!Pref.pyPluginEnabled) return 'Python 引擎插件已停用（插件中心可开启）';
    if (Platform.isWindows) {
      final rt = await PyRuntime.locate()
          .timeout(const Duration(seconds: 5), onTimeout: () => null);
      if (rt == null) {
        return '未安装 Python 运行时插件（python-win），请到插件中心安装';
      }
      return null;
    }
    final installed = await PyPluginManager.isInstalled()
        .timeout(const Duration(seconds: 5), onTimeout: () => true);
    if (!installed) return '未安装 Python 引擎插件';
    return null;
  }
  if (s.isJar && !Platform.isAndroid) return 'jar 源仅 Android'; // km fork
  if (s.isQjs || s.isDrpy3) {
    final av = await Drpy3Service.availability().timeout(
      const Duration(seconds: 5),
      onTimeout: () => (usable: true, reason: null),
    );
    return av.usable ? null : av.reason;
  }
  return null;
}

/// 播放步可选执行判定：详情通过且能取到第一集
typedef _EpisodeRef = (String flag, String playUrl);

/// 批量检测里「无限制档」的兜底上限（公开供单测）：
/// 停止按钮靠「当前步超时」在步间折返，真无限会让整轮永不收尾
/// （静态 _checking 卡死、重进页面「开始」被静默弹回，需重启才恢复）。
const Duration siteCheckEngineUnlimitedCap = Duration(seconds: 60);

/// 检测单步的外层上限（纯函数，公开供单测）。
///
/// - 本地引擎源（py/qjs/dr3）：走「本地源限速」档位表——这一档是用户对
///   「等源多久」的显式选择，检测作为诊断动作同样必须服从（此前用检测页
///   滑杆 3–30s 硬压，性能档 15s 读档被压到 10s、无限制档形同虚设）。
/// - 首步 [method]=='home' 额外与 coldStartLimit 取大：引擎冷建/模块装载
///   实测可达 40s+，外层先掐死会误判「可用源」为 dead。
/// - 其它源（t4/cms/未知）：检测页滑杆口径 [httpStepTimeout]（诊断动作
///   自己的预算，与源引擎无关）。
Duration? siteCheckStepLimit(
  T4Site site,
  String method, {
  required Duration httpStepTimeout,
}) {
  if (!LocalSourceLimits.isLocalEngineSite(site)) return httpStepTimeout;
  final inner =
      LocalSourceLimits.timeoutOf(method) ?? siteCheckEngineUnlimitedCap;
  if (method != 'home') return inner;
  final cold = LocalSourceLimits.coldStartLimit ?? siteCheckEngineUnlimitedCap;
  return cold > inner ? cold : inner;
}

/// 单源四步检测（§2.1 链式真实 ID + 跳过链 + 占位过滤）。每步独立超时
/// （Future 层 `.timeout()`，不动 T4Client 协议层）。[opt.playCheck] 开启时
/// 详情通过后追加 play 步（取第一集，判定含 url/jx/parse 任一，不计分 D4）。
/// [cancelled]：批量停止探针（每步之间检查）——命中立即返回占位结果，
/// 在途等待从「跑完剩余全部步（最坏 5×stepTimeout）」缩到「当前 1 步超时」；
/// 占位结果由调度器 stale() 丢弃，不会进报告。
Future<SiteCheckResult> checkOne(
  T4Site site,
  SiteCheckOptions opt, {
  bool Function()? cancelled,
}) async {
  bool stopped() => cancelled?.call() ?? false;
  SiteCheckResult aborted() => SiteCheckResult(
        siteKey: site.key,
        siteName: site.name,
        siteType: typeBadgeOf(site),
        verdict: SiteVerdict.dead,
        okSteps: 0,
        totalSteps: 0,
        costMs: 0,
        steps: const [],
        checkedAt: DateTime.now().millisecondsSinceEpoch,
      );

  // 引擎未装特判（D3）：灰态秒回，不产生任何步骤、不烧超时
  if (stopped()) return aborted();
  // WEB 源免检（2026-10-14 用户需求）：无协议层六方法，HTTP 探活无
  // 意义——api 非空直接判 healthy（「填错了」进不了 isWeb 分类：
  // normalizeWebApi 归一化前置，乱填地址落 t4/cms 桶照常检）；
  // api 空 = 配置残缺判 dead
  if (site.isWeb) {
    final bad = site.api.trim().isEmpty;
    return SiteCheckResult(
      siteKey: site.key,
      siteName: site.name,
      siteType: typeBadgeOf(site),
      verdict: bad ? SiteVerdict.dead : SiteVerdict.healthy,
      okSteps: bad ? 0 : 1,
      totalSteps: 1,
      costMs: 0,
      steps: const [],
      checkedAt: DateTime.now().millisecondsSinceEpoch,
    );
  }
  final unavailable = await engineUnavailableReason(site);
  if (unavailable != null) {
    return SiteCheckResult(
      siteKey: site.key,
      siteName: site.name,
      siteType: typeBadgeOf(site),
      verdict: SiteVerdict.notSupported,
      okSteps: 0,
      totalSteps: 0,
      costMs: 0,
      steps: const [],
      checkedAt: DateTime.now().millisecondsSinceEpoch,
    );
  }

  final steps = <SiteCheckStep>[];
  var okSteps = 0;
  final sw = Stopwatch()..start();
  // 独立实例：检测全程只读用户状态，不污染 current/lastSiteKey/缓存（§2.1）
  final client = T4Client(site);

  /// 每步外层上限（2026-10-17「本地源限速」全局生效）：
  /// - 本地引擎源（py/qjs/dr3）→ 档位表（性能 读15/play20 · 常规 60 ·
  ///   无限制 打 [engineUnlimitedCap] 折）；引擎内部各客户端已按同表限时，
  ///   本层只是「逃逸超时」的最后网。
  /// - 首步 home 额外给冷启动让路（spawn/模块装载可达 40s+）：外层取
  ///   max(读档, coldStartLimit)，否则「慢但可用」的引擎源会被外层先掐死，
  ///   而内层其实还在正常等。
  /// - HTTP 源（t4/cms）→ 检测页滑杆口径（诊断动作自己的预算）。
  Duration? stepLimitOf(String name) =>
      siteCheckStepLimit(site, name, httpStepTimeout: opt.stepTimeout);

  /// 跑一步：计时 + 超时 + 异常收口，成功计分
  Future<SiteCheckStep> runStep(
    String name,
    Future<SiteCheckStep> Function() fn,
  ) async {
    final s0 = Stopwatch()..start();
    final limit = stepLimitOf(name);
    SiteCheckStep st;
    try {
      final f = fn();
      st = (await (limit == null ? f : f.timeout(limit))).copyWith(
        costMs: s0.elapsedMilliseconds,
      );
    } on TimeoutException {
      st = SiteCheckStep(
        step: name,
        ok: false,
        costMs: s0.elapsedMilliseconds,
        error: '超时(${(limit?.inMilliseconds ?? 0)}ms)',
      );
    } catch (e) {
      st = SiteCheckStep(
        step: name,
        ok: false,
        costMs: s0.elapsedMilliseconds,
        error: '$e',
      );
    }
    steps.add(st);
    if (st.ok) okSteps++;
    return st;
  }

  // ── 步 1 首页 ──
  ({List<T4Category> classes, Map<String, List<T4FilterGroup>> filters,
          List<T4Vod> list})?
      homeData;
  await runStep('home', () async {
    final data = await client.home();
    homeData = data;
    final ok = data != null && data.classes.isNotEmpty;
    return SiteCheckStep(
      step: 'home',
      ok: ok,
      costMs: 0,
      items: data?.classes.length ?? 0,
      error: ok ? null : '空数据',
    );
  });

  if (opt.mode == SiteCheckMode.quick) {
    // 快速模式（D1）：home 通过即可用；「挂了再用 home 的分类做 1 次容错」
    // 落地为——请求成功但 classes 空（假数据源）时，用 home 返回的推荐流
    // 再确认一次，非空 → healthy（标注容错），否则 dead；请求异常直接 dead
    final homeStep = steps.first;
    var verdict = homeStep.ok ? SiteVerdict.healthy : SiteVerdict.dead;
    if (!homeStep.ok && homeStep.error == '空数据' && homeData != null) {
      final ok = hasUsableVods(homeData!.list);
      steps.add(SiteCheckStep(
        step: 'home',
        ok: ok,
        costMs: 0,
        items: homeData!.list.length,
        skipped: ok ? '容错通过' : '容错仍空',
      ));
      if (ok) okSteps++;
      verdict = ok ? SiteVerdict.healthy : SiteVerdict.dead;
    }
    return SiteCheckResult(
      siteKey: site.key,
      siteName: site.name,
      siteType: typeBadgeOf(site),
      verdict: verdict,
      okSteps: okSteps,
      totalSteps: 1,
      costMs: sw.elapsedMilliseconds,
      slow:
          sw.elapsedMilliseconds > opt.slowMs && verdict == SiteVerdict.healthy,
      steps: steps,
      checkedAt: DateTime.now().millisecondsSinceEpoch,
    );
  }

  // ── 全量模式：home 失败 → 分类/详情标 skipped（不盲跑），搜索仍独立跑 ──
  final homeOk = steps.first.ok;
  final firstTid = homeData?.classes
      .where((c) => c.typeId.isNotEmpty)
      .firstOrNull
      ?.typeId;

  if (homeOk && firstTid != null) {
    if (stopped()) return aborted();
    // ── 步 2 分类（链式真实 type_id）──
    T4Page? catPage;
    await runStep('category', () async {
      catPage = await client.category(tid: firstTid, pg: 1);
      final ok = catPage != null && hasUsableVods(catPage!.list);
      return SiteCheckStep(
        step: 'category',
        ok: ok,
        costMs: 0,
        items: catPage?.list.length ?? 0,
        error: ok ? null : '空数据',
      );
    });

    // ── 步 3 详情（链式真实 vod_id；playable 附加不计分）──
    final firstVod = catPage?.list
        .where((v) => v.isValid && !isPlaceholderVod(v) && v.vodId.isNotEmpty)
        .firstOrNull;
    if (firstVod != null) {
      if (stopped()) return aborted();
      T4Vod? vod;
      await runStep('detail', () async {
        vod = await client.detail(firstVod.vodId);
        final ok = vod != null;
        return SiteCheckStep(
          step: 'detail',
          ok: ok,
          costMs: 0,
          items: ok ? _episodeCountOf(vod!) : 0,
          error: ok ? null : '空数据',
          playable: ok && _episodeCountOf(vod!) > 0,
        );
      });
      // (5) 播放验证（D4 可选默认关，不计分）：详情通过后取第一集
      if (stopped()) return aborted();
      if (opt.playCheck && vod != null) {
        final ep = _firstEpisodeOf(vod!);
        if (ep != null) {
          await runStep('play', () async {
            final json = await client.playRaw(playUrl: ep.$2, flag: ep.$1);
            final ok = json != null &&
                ((json['url']?.toString().isNotEmpty ?? false) ||
                    (json['jx']?.toString().isNotEmpty ?? false) ||
                    (json['parse']?.toString().isNotEmpty ?? false));
            return SiteCheckStep(
              step: 'play',
              ok: ok,
              costMs: 0,
              error: ok ? null : '无直链返回',
            );
          });
        }
      }
    } else {
      steps.add(const SiteCheckStep(
        step: 'detail',
        ok: false,
        costMs: 0,
        skipped: '无条目数据',
      ));
    }
  } else {
    steps
      ..add(SiteCheckStep(
        step: 'category',
        ok: false,
        costMs: 0,
        skipped: homeOk ? '无分类数据' : '首页失败',
      ))
      ..add(SiteCheckStep(
        step: 'detail',
        ok: false,
        costMs: 0,
        skipped: homeOk ? '无条目数据' : '首页失败',
      ));
  }

  // play 步不计分（D4）：成功时回退 runStep 的计数（失败本来就没计）
  final playStep = steps.firstWhereOrNull((s) => s.step == 'play');
  if (playStep != null && playStep.ok) okSteps--;

  // ── 步 4 搜索（searchable=0 跳过且总分按 3 步制；失败不阻塞前序计分）──
  if (stopped()) return aborted();
  var totalSteps = 4;
  if (!site.canSearch) {
    totalSteps = 3;
    steps.add(const SiteCheckStep(
      step: 'search',
      ok: false,
      costMs: 0,
      skipped: '源声明不可搜索',
    ));
  } else {
    await runStep('search', () async {
      final page = await client.search(opt.keyword, pg: 1);
      final ok = hasUsableVods(page.list);
      return SiteCheckStep(
        step: 'search',
        ok: ok,
        costMs: 0,
        items: page.list.length,
        error: ok ? null : '关键词无结果（0 条）',
      );
    });
  }

  final costMs = sw.elapsedMilliseconds;
  return SiteCheckResult(
    siteKey: site.key,
    siteName: site.name,
    siteType: typeBadgeOf(site),
    verdict: checkVerdictOf(okSteps: okSteps, totalSteps: totalSteps),
    okSteps: okSteps,
    totalSteps: totalSteps,
    costMs: costMs,
    slow: costMs > opt.slowMs,
    steps: steps,
    checkedAt: DateTime.now().millisecondsSinceEpoch,
  );
}

/// 选集总数（playable 附加指标，T4Vod.playUrl $$$ 线路 # 分集）
int _episodeCountOf(T4Vod v) {
  if (v.playUrl.isEmpty) return 0;
  var total = 0;
  for (final line in v.playUrl.split(r'$$$')) {
    total += line.split('#').where((e) => e.trim().isNotEmpty).length;
  }
  return total;
}

/// 第一集 (flag=线路名, playUrl=集内 name$url 的 url 段)
_EpisodeRef? _firstEpisodeOf(T4Vod v) {
  if (v.playUrl.isEmpty) return null;
  for (final line in v.playUrl.split(r'$$$')) {
    for (final ep in line.split('#')) {
      final seg = ep.split(r'$');
      if (seg.length >= 2 && seg.last.trim().isNotEmpty) {
        return (line, seg.last);
      }
    }
  }
  return null;
}

// ============ 分桶调度引擎（§2.3） ============

/// 批量检测调度器（静态单例，同一时刻至多一轮在跑）。
///
  /// **分桶并发（D6 铁律 + 2026-10-13 py 修订 + 2026-10-14 qjs 放开）**：
  /// HTTP 桶（t4/cms，纯网络 IO）并发 [SiteCheckOptions.concurrency]
  /// （默认 16 可调 1–32）；**py 桶并发 8**——per-instance 锁天然隔离 +
  /// 插件 ≥1.2.0 读方法绕锁并发；**qjs 桶并发 8**（2026-10-14 用户拍板，
  /// qjsstress 压测 8/16 档存活背书）——so 的 per-context 回调表已根治
  /// 跨 isolate SIGABRT（2026-09-20 qjs_ultra 补丁，dr3 池多实例并存
  /// 线上既有形态佐证），QjsRunnerPool maxIdle 放开 8；坏 JS 源的 unwind
  /// 重入崩溃由检测期强制 IPC 兜底（子进程死自愈）；
  /// **drpy3 桶恒 1**——Drpy3Service 单 worker isolate 同步串行是结构性的。
///
/// **停止（协作式+步间折返）**：[stop] 翻标志，在途单步靠 Future 超时收尾，
/// 但 checkOne 每步之间检查探针即刻折返——停止等待 ≤ 当前 1 步超时（原为
/// 剩余全部步，最坏 5×stepTimeout）。停止后已完成的源结果保留（onResult
/// 已交付）。**代际守卫**：stop→run 的旧尾巴按 runSeq 过期静默丢弃
///（VodController _siteSeq 同范式）。
class SiteChecker {
  SiteChecker._();

  static int _seq = 0;
  static bool _checking = false;
  static bool _stopRequested = false;

  /// 检测是否进行中（UI 态：进度区显隐 / 重入提示）
  static bool get isChecking => _checking;

  /// 当前运行代际（UI 侧对照判断结果是否属于本轮）
  static int get runSeq => _seq;

  /// 优雅停止：标志位翻转，在途步靠超时收尾
  static void stop() => _stopRequested = true;

  /// 批量检测：[sites] 由调用方按 scope/禁用态无关原则给全量待测源
  /// （检测与启停正交，禁用源照测）。回调逐源交付；返回本轮结果集
  ///（停止时为已完成部分）。重入（检测中再 run）返回 **null**——调用方
  /// 必须区分忙拒与「0 源完成」：空表曾把上层引导去清结果/落空报告，
  /// 覆盖掉上次完整报告（2026-10-08 实锤）。
  static Future<List<SiteCheckResult>?> run({
    required List<T4Site> sites,
    required SiteCheckOptions options,
    void Function(SiteCheckResult result)? onResult,
    void Function(int done, int total)? onProgress,
  }) async {
    if (_checking) return null;
    _checking = true;
    _stopRequested = false;
    final seq = ++_seq;
    final sw = Stopwatch()..start();
    final results = <SiteCheckResult>[];
    var done = 0;
    final total = sites.length;

    bool stale() => _stopRequested || seq != _seq;

    Future<void> checkAndDeliver(T4Site s) async {
      // cancelled=stale：停止后代际过期都让 checkOne 在步间即刻折返，
      // 在途等待只剩当前 1 步（≤stepTimeout），不再是剩余全部步
      final r = await checkOne(s, options, cancelled: stale);
      if (stale()) return; // 停止/代际过期 → 静默丢弃（结果不进报告）
      results.add(r);
      onResult?.call(r);
      done++;
      onProgress?.call(done, total);
    }

    final httpSites = sites.whereNot(isEngineBucket).toList();
    final engineSites = sites.where(isEngineBucket).toList();


    // HTTP 桶：固定并发滑动窗口（cursor 单调推进，单 isolate 无竞态）
    var httpCursor = 0;
    Future<void> httpWorker() async {
      while (httpCursor < httpSites.length) {
        if (stale()) return;
        final s = httpSites[httpCursor++];
        await checkAndDeliver(s);
      }
    }

    // 引擎桶细分（2026-10-13 py 性能重构 / 2026-10-14 qjs 放开）：py 源
    // per-instance 锁天然隔离不同源 + 插件 ≥1.2.0 读方法绕锁并发 —— py 桶
    // 并发 8；qjs 桶并发 8（2026-10-14 用户拍板，qjsstress 压测 8/16 档
    // 存活背书；so 的 per-context 回调表已根治跨 isolate SIGABRT，坏 JS
    // 源的 unwind 重入崩溃由本段强制 IPC 兜底 = 子进程死自愈不崩主进程）；
    // drpy3 维持 1（Drpy3Service 单 worker 同步串行是 isolate 结构性的，
    // 多 worker 化二期）
    final pySites = [for (final s in engineSites) if (s.isPy) s];
    final qjsSites = [for (final s in engineSites) if (s.isQjs) s];
    final dr3Sites = [for (final s in engineSites) if (s.isDrpy3) s];

    /// 引擎桶执行：[parallel]=1 顺序单流；>1 滑动窗口并发（py/qjs 桶）
    /// ——与 HTTP 桶 worker 同款 cursor 模型
    Future<void> engineLoop(List<T4Site> sites, {int parallel = 1}) async {
      if (parallel <= 1 || sites.length <= 1) {
        for (final s in sites) {
          if (stale()) return;
          await checkAndDeliver(s);
        }
        return;
      }
      var cursor = 0;
      Future<void> worker() async {
        while (cursor < sites.length) {
          if (stale()) return;
          final s = sites[cursor++];
          await checkAndDeliver(s);
        }
      }

      await Future.wait([
        for (var i = 0; i < parallel.clamp(1, sites.length); i++) worker(),
      ]);
    }

    // 引擎段的进程隔离由 Pref.qjsIpcEnabled 常态默认开承担（2026-10-15
    // 起 dr2/cat/dr3 全部跑在 :qjs 子进程），检测期不再临时改写开关——
    // 旧的「临时开→恢复原值」把灰度期 false 显式落盘，默认翻转对存量失效
    try {
      final httpPool = httpSites.isEmpty
          ? Future.value()
          : Future.wait([
              for (var i = 0;
                  i < options.concurrency.clamp(1, httpSites.length);
                  i++)
                httpWorker(),
            ]);
      await Future.wait([
        httpPool,
        // py 桶并发可配（插件卡滑块 0-32 默认 8；1.2.1 插件热路径零锁化
        // 后吞吐上限大幅提高；I/O 型源 requests 释放 GIL 重叠）
        engineLoop(pySites, parallel: Pref.pyEngineConcurrency),
        // qjs 桶并发可配（插件卡滑块 0-32 默认 8；qjsstress 压测 8/16
        // 档存活背书）：冷 spawn ~3s/源的串行时代结束；坏源 unwind 崩溃
        // 打死引擎进程时 IPC 自愈重绑（其余在跑源标失败重试，可接受）
        engineLoop(qjsSites, parallel: Pref.qjsEngineConcurrency),
        engineLoop(dr3Sites),
      ]);
    } finally {
      if (seq == _seq) {
        // 仅本轮收尾才落 _checking（已被新一轮顶替时由新一轮管理）
        _checking = false;
        _stopRequested = false;
      }
      Audit.log('site.check.batch',
          after: {
            'scope': options.scope.name,
            'mode': options.mode.name,
            'count': '${results.length}/$total',
            'cost': '${sw.elapsedMilliseconds}ms',
          },
          ok: !stale());
    }
    return results;
  }
}

