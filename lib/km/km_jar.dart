import 'dart:io' show Platform;

import 'package:flutter/services.dart' show MethodChannel, PlatformException;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart' show LocalGatewayPort;
import 'package:ds_player/utils/extension/num_ext.dart' show toIntOrNull;
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/url_normalize.dart';

/// km fork：TVBox jar（`csp_*`）源客户端，与 PySpiderClient/QjsSpiderClient 六方法同构。
/// 执行在 Android 原生 `KmJarBridge`（MethodChannel `km/jar`，DexClassLoader）。
/// 站点形态：sourceType `jar`，api = `csp_类名@jar地址`（jar 地址随 api 走，历史/收藏/
/// 三元组都不丢；类名里不会有 `@`）。
class KmJarClient {
  KmJarClient(this.site);
  final T4Site site;

  static const _ch = MethodChannel('km/jar');

  /// 最近调用的 jar 源：爬虫自拼的 `http://127.0.0.1:9978/proxy?do=…` 不带 siteKey，网关按它路由。
  static T4Site? lastSite;

  static bool get supported => Platform.isAndroid;

  /// TVBox 站点 → jar 源 api；不是 jar 源返回 null。[spider] = 配置级 spider 字段，
  /// 站点自带 `jar` 优先；相对地址按 [base] 补全（`;md5;…` 后缀原样保留）。
  static String? apiOf(Map s, {Object? spider, String base = ''}) {
    if (s['type']?.toString() != '3') return null;
    // 已是 `csp_类名@jar` 形态（转换层合并过的）原样认
    final m = RegExp(r'^(csp_[\w.$]+)(?:@(.+))?$').firstMatch(s['api']?.toString().trim() ?? '');
    if (m == null) return null;
    final api = m.group(1)!;
    var jar = (m.group(2) ?? s['jar'] ?? spider)?.toString().trim() ?? '';
    if (jar.isEmpty) return null;
    if (jar.startsWith('./') || jar.startsWith('../')) jar = normalizeRelativeUrl(jar, [base]);
    if (!jar.startsWith('http') && !jar.startsWith('img+http')) return null; // assets://、file:// 等不支持
    return '$api@$jar';
  }

  Map<String, Object> get _site =>
      {'key': site.key, 'api': site.api, 'ext': site.ext, 'port': LocalGatewayPort.value ?? 9978};

  Future<Map<String, dynamic>?> _call(String method, List<Object?> args) async {
    lastSite = site;
    String? raw;
    try {
      raw = await _ch.invokeMethod<String>('call', {'site': _site, 'method': method, 'args': args});
    } on PlatformException catch (e) {
      throw Exception('jar 源：${e.message}');
    }
    if (raw == null || raw.isEmpty) return null;
    // 爬虫写死 9978；网关端口被占顺延时改写成实际端口
    final port = LocalGatewayPort.value;
    if (port != null && port != 9978) raw = raw.replaceAll('127.0.0.1:9978/', '127.0.0.1:$port/');
    return JsonUtils.parseMap(raw);
  }

  Future<({List<T4Category> classes, Map<String, List<T4FilterGroup>> filters, List<T4Vod> list})> home() async {
    final json = await _call('home', [true]);
    final filters = <String, List<T4FilterGroup>>{};
    final raw = json?['filters'];
    if (raw is Map) {
      raw.forEach((tid, groups) {
        if (groups is List) {
          filters[tid.toString()] = [for (final g in groups) if (g is Map) T4FilterGroup.fromJson(Map<String, dynamic>.from(g))];
        }
      });
    }
    var list = _vods(json?['list']);
    if (list.isEmpty) list = _vods((await _call('homeVod', const []))?['list']);
    return (
      classes: [for (final e in json?['class'] as List? ?? const []) if (e is Map) T4Category.fromJson(Map<String, dynamic>.from(e))],
      filters: filters,
      list: list,
    );
  }

  Future<T4Page> category({required String tid, int pg = 1, Map<String, String> ext = const {}}) async {
    final json = await _call('category', [tid, '$pg', true, ext]);
    final list = _vods(json?['list']);
    return T4Page(list: list, page: pg, hasNext: _hasNext(json, list, pg));
  }

  Future<T4Vod?> detail(String vodId) async {
    final list = _vods((await _call('detail', [[vodId]]))?['list']);
    for (final v in list) {
      if (v.vodId == vodId) return v;
    }
    return list.isEmpty ? null : list.first;
  }

  Future<T4Page> search(String keyword, {int pg = 1}) async {
    final json = await _call('search', [keyword, false, '$pg']);
    final list = _vods(json?['list']);
    return T4Page(list: list, page: pg, hasNext: _hasNext(json, list, pg));
  }

  /// playerContent 原始 JSON（TVBox 形态 parse/url/header）进既有 PlayResolver
  Future<Map<String, dynamic>?> playRaw({required String playUrl, String flag = ''}) =>
      _call('play', [flag, playUrl, const <String>[]]);

  Future<dynamic> action(String action) async {
    lastSite = site;
    final raw = await _ch.invokeMethod<String>('call', {'site': _site, 'method': 'action', 'args': [action]});
    if (raw == null) return null;
    return JsonUtils.parse(raw) ?? raw;
  }

  /// 网关 /proxy 转发：返回 [status, contentType, bytes, headers]（_writeProxyResult 口径）
  Future<List?> proxy(Map<String, String> params) async {
    final r = await _ch.invokeMapMethod<String, dynamic>('proxy', {'site': _site, 'params': params});
    if (r == null) return null;
    return [r['status'], r['type'], r['body'], r['headers']];
  }

  List<T4Vod> _vods(dynamic raw) => raw is! List
      ? <T4Vod>[]
      : [for (final e in raw) if (e is Map) T4Vod.fromJson(Map<String, dynamic>.from(e))].where((v) => v.isValid).toList();

  bool _hasNext(Map<String, dynamic>? json, List<T4Vod> list, int pg) {
    if (json == null || list.isEmpty) return false;
    final pc = toIntOrNull(json['pagecount']) ?? toIntOrNull(json['totalPages']);
    if (pc != null) return pg < pc;
    final limit = toIntOrNull(json['limit']), total = toIntOrNull(json['total']);
    if (limit != null && limit > 0 && total != null) return pg * limit < total;
    return true;
  }
}
