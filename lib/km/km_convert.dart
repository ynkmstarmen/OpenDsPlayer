import 'dart:convert' show base64, jsonEncode, utf8;

import 'package:ds_player/km/km_jar.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/url_normalize.dart';

/// 转换结果：config 交给上游 SiteController._parseConfigMap（只认 sites 数组）
class KmConvertResult {
  KmConvertResult(this.config, {this.jarSkipped = 0, this.jarAccepted = 0, this.otherSkipped = 0, this.repos = 0, this.reposFailed = 0});
  final Map<String, dynamic> config;
  final int jarAccepted;
  final int jarSkipped;
  final int otherSkipped;
  final int repos;
  final int reposFailed;
}

typedef KmFetch = Future<dynamic> Function(String url);

/// km fork 转换层：TVBox 多仓索引（`urls`）/单仓配置（`sites`）→ 上游可跑的 sites。
///
/// 上游 `_parseConfigMap` 本来就吃 TVBox 站点格式（type 0/1 CMS、type 3 的
/// js/drpy2/drpy3/py(hipy)/html、type 4 T4），这里只补它没有的三件事：
/// 多仓展开、常见混淆解码、跨仓规范化（相对地址按各仓自己的地址补全、key 重写去重）。
/// jar（`csp_*`）源：带 jar 地址（站点 `jar` 或仓级 `spider`）的收进来交给原生宿主（KmJarClient），
/// 拿不到 jar 地址的跳过并计数。
abstract final class KmConvert {
  static const maxRepos = 120;
  static const maxDepth = 2;
  static const parallel = 6;
  static const repoTimeout = Duration(seconds: 8);

  // ---------- 解码 ----------

  static final _prefixB64 = RegExp(r'[A-Za-z0-9]{8}\*\*');

  /// 把一次 GET 的结果（Map/List/String）解成配置 Map；解不出返回 null。
  /// 覆盖：纯 JSON / JSON5 / BOM / 开头杂字符 / `xxxxxxxx**` base64 /
  /// 图片尾部 `**` base64 / 整体 base64。`2423` 开头的 AES 仓不支持。
  static Map<String, dynamic>? decode(dynamic data) {
    if (data is Map) return Map<String, dynamic>.from(data);
    if (data is List<int>) data = utf8.decode(data, allowMalformed: true);
    if (data is! String) return null;
    var t = data.replaceFirst('\ufeff', '').trim();
    if (t.isEmpty || t.startsWith('2423')) return null;
    if (!t.startsWith('{')) {
      final m = _prefixB64.firstMatch(t);
      final star = t.lastIndexOf('**');
      if (m != null) {
        t = _b64(t.substring(m.end)) ?? t;
      } else if (star >= 0 && !t.contains('{')) {
        t = _b64(t.substring(star + 2)) ?? t; // 图片尾部藏 base64
      } else if (!t.contains('{')) {
        t = _b64(t) ?? t;
      }
    }
    final j = t.indexOf('{');
    if (j < 0) return null;
    t = t.substring(j);
    final v = JsonUtils.parse(t) ??
        JsonUtils.parse(t.replaceAll(RegExp(r'^\s*//.*$', multiLine: true), ''));
    return v is Map ? Map<String, dynamic>.from(v) : null;
  }

  static String? _b64(String s) {
    var c = s.trim().replaceAll(RegExp(r'\s'), '');
    if (c.isEmpty) return null;
    c = c.padRight((c.length + 3) ~/ 4 * 4, '=');
    try {
      final out = utf8.decode(base64.decode(c), allowMalformed: true);
      return out.contains('{') ? out : null;
    } catch (_) {
      return null;
    }
  }

  // ---------- 分类 ----------

  static bool isJar(Map s) {
    final api = s['api']?.toString() ?? '';
    return api.startsWith('csp_') || (s['type']?.toString() == '3' && api.toLowerCase().endsWith('.jar'));
  }

  /// 上游能跑的类型（与 `_parseConfigMap` 的分流口径一致）
  static bool isRunnable(Map s) {
    final t = s['type']?.toString();
    final api = (s['api']?.toString() ?? '').toLowerCase();
    if (api.isEmpty) return false;
    if (t == '0' || t == '1' || t == '4') return true;
    if (t != '3') return false;
    return api.contains('.py') ||
        api.contains('.js?') ||
        api.endsWith('.js') ||
        api.startsWith('web://') ||
        api.endsWith('.html') ||
        api.endsWith('.htm');
  }

  static String hash8(String s) {
    var h = 0x811c9dc5;
    for (final c in utf8.encode(s)) {
      h ^= c;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  static String _extKey(dynamic ext) => ext == null ? '' : (ext is String ? ext : jsonEncode(ext));

  static String _rel(String v, String base) =>
      (v.startsWith('./') || v.startsWith('../')) && base.isNotEmpty ? normalizeRelativeUrl(v, [base]) : v;

  /// 收一个仓的 sites 进 [out]（按 type|api|ext 去重），返回 (jar 跳过数, 其它跳过数, jar 收录数)
  static (int, int, int) _collect(List sites, String base, String repoName, Map<String, Map<String, dynamic>> out,
      {Object? spider}) {
    var jar = 0, other = 0, jarOk = 0;
    for (final raw in sites) {
      if (raw is! Map) continue;
      final jarApi = KmJarClient.apiOf(raw, spider: spider, base: base);
      if (jarApi != null) {
        final s = Map<String, dynamic>.from(raw)..remove('jar');
        s['api'] = jarApi;
        if (s['ext'] is String) s['ext'] = _rel(s['ext'] as String, base);
        if (_put(s, repoName, out)) jarOk++;
        continue;
      }
      if (isJar(raw)) {
        jar++;
        continue;
      }
      if (!isRunnable(raw)) {
        other++;
        continue;
      }
      final s = Map<String, dynamic>.from(raw);
      final api = s['api'].toString().trim();
      // 相对地址以「这个仓自己的地址」补全；合并后上游再按卡地址补全就错了
      s['api'] = base.isEmpty ? api : normalizeRelativeUrl(api, [base]);
      if (s['ext'] is String) s['ext'] = _rel(s['ext'] as String, base);
      for (final f in const ['icon', 'logo']) {
        if (s[f] is String) s[f] = _rel(s[f] as String, base);
      }
      _put(s, repoName, out);
    }
    return (jar, other, jarOk);
  }

  /// key 重写去重后放进 [out]；已有返回 false
  static bool _put(Map<String, dynamic> s, String repoName, Map<String, Map<String, dynamic>> out) {
    final id = 'km_${hash8('${s['type']}|${s['api']}|${_extKey(s['ext'])}')}';
    if (out.containsKey(id)) return false;
    s['key'] = id; // 跨仓不撞、刷新后不变（历史/收藏靠 key）
    final name = (s['name'] ?? '').toString().trim();
    s['name'] = name.isEmpty ? id : name;
    if (repoName.isNotEmpty) s['kmRepo'] = repoName;
    out[id] = s;
    return true;
  }

  /// 单仓配置规范化（快照卡 / 单仓地址）
  static KmConvertResult normalizeSingle(Map config, String url, {List extra = const []}) {
    final out = <String, Map<String, dynamic>>{};
    final (jar, other, ok1) =
        _collect(config['sites'] is List ? config['sites'] as List : const [], url, '', out, spider: config['spider']);
    final (j2, o2, ok2) = _collect([for (final e in extra) if (e is Map && e['api'] != null) e], '', 'github', out);
    return KmConvertResult(
      {'sites': out.values.toList(), if (config['parses'] is List) 'parses': config['parses']},
      jarSkipped: jar + j2,
      jarAccepted: ok1 + ok2,
      otherSkipped: other + o2,
      repos: 1,
    );
  }

  /// 多仓展开：urls[] → 并发拉取 → 解码 → 嵌套索引再展一层 → 合成 {sites, parses}。
  /// [extra] = github_sources.json：元素带 api 当站点，带 url 当仓。
  static Future<KmConvertResult> expand(Map index, String indexUrl, KmFetch fetch, {List extra = const []}) async {
    final queue = <(String, String, int)>[];
    final seen = <String>{};
    void enqueue(List? urls, String base, int depth) {
      for (final u in urls ?? const []) {
        if (u is! Map) continue;
        final url = normalizeRelativeUrl((u['url'] ?? '').toString().trim(), [base]);
        if (!url.startsWith('http') || !seen.add(url) || seen.length > maxRepos) continue;
        queue.add(((u['name'] ?? '').toString(), url, depth));
      }
    }

    enqueue(index['urls'] as List?, indexUrl, 1);
    enqueue([for (final e in extra) if (e is Map && e['api'] == null && e['url'] != null) e], '', 1);

    final out = <String, Map<String, dynamic>>{};
    final (gj, go, gk) = _collect([for (final e in extra) if (e is Map && e['api'] != null) e], '', 'github', out);
    var jar = gj, other = go, jarOk = gk, ok = 0, failed = 0;
    List? parses;

    Future<void> one((String, String, int) item) async {
      final (name, url, depth) = item;
      Map<String, dynamic>? cfg;
      try {
        cfg = decode(await fetch(url).timeout(repoTimeout));
      } catch (_) {}
      if (cfg == null) {
        failed++;
        return;
      }
      if (cfg['sites'] is List) {
        ok++;
        final (j, o, k) = _collect(cfg['sites'] as List, url, name, out, spider: cfg['spider']);
        jar += j;
        other += o;
        jarOk += k;
        if (parses == null && cfg['parses'] is List && (cfg['parses'] as List).isNotEmpty) {
          parses = cfg['parses'] as List;
        }
      } else if (cfg['urls'] is List && depth < maxDepth) {
        ok++;
        enqueue(cfg['urls'] as List, url, depth + 1);
      } else {
        failed++;
      }
    }

    // 滑动窗口：队列在运行中会因嵌套索引增长
    var cursor = 0;
    Future<void> worker() async {
      while (cursor < queue.length) {
        await one(queue[cursor++]);
      }
    }

    while (cursor < queue.length) {
      await Future.wait([for (var i = 0; i < parallel; i++) worker()]);
    }
    return KmConvertResult(
      {'sites': out.values.toList(), 'parses': ?parses},
      jarSkipped: jar,
      jarAccepted: jarOk,
      otherSkipped: other,
      repos: ok,
      reposFailed: failed,
    );
  }
}
