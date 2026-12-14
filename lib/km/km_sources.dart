import 'dart:convert' show jsonDecode, utf8;
import 'dart:io' show HttpClient, HttpStatus;

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show rootBundle;

import 'package:ds_player/km/km_endpoints.dart';
import 'package:ds_player/utils/storage.dart';

/// km fork：动态源列表（本仓库 km-sources 分支，每周由刷新脚本更新）。
///
/// 启动时拉 manifest（镜像依次试，每个 3 秒），版本比本地新才逐个拉 lite/full；
/// 按 manifest 里的 sha256 校验**原始字节**，通过才写缓存（Hive site box `km:src:<组>`）。
/// 某个镜像内容过期或校验不过就换下一个；都不行保留上次缓存，没有缓存用内置 github_sources.json。
abstract final class KmSources {
  static const timeout = Duration(seconds: 3);
  static const groups = ['lite', 'full'];
  static String _key(String g) => 'km:src:$g';

  /// 内置 github_sources.json 的版本；远程版本必须比它（或缓存）大才替换
  static int builtinVersion = 0;

  /// 本次启动从远程拉到并校验通过的组
  static final updatedThisRun = <String>{};

  static Future<void> init() async {
    try {
      final v = jsonDecode(await rootBundle.loadString('assets/km/github_sources.json'));
      builtinVersion = v is Map && v['version'] is num ? (v['version'] as num).toInt() : 0;
    } catch (_) {}
  }

  static Map? _cached(String g) {
    try {
      final v = GStorage.site.get(_key(g));
      return v is Map ? v : null;
    } catch (_) {
      return null; // 单测等没初始化 Hive 的场景
    }
  }

  static List? _sitesOf(String text) {
    try {
      final v = jsonDecode(text);
      final s = v is Map ? v['sites'] : null;
      return s is List && s.isNotEmpty ? s : null;
    } catch (_) {
      return null;
    }
  }

  /// 已校验的缓存站点列表；没有返回 null（调用方用内置源）
  static List? cachedSites(String g) {
    final t = _cached(g)?['text'];
    return t is String ? _sitesOf(t) : null;
  }

  static int versionOf(String g) =>
      cachedSites(g) == null ? builtinVersion : ((_cached(g)?['ver'] as num?)?.toInt() ?? builtinVersion);

  /// 远程 / 缓存 / 内置
  static String sourceOf(String g) =>
      updatedThisRun.contains(g) ? '远程' : (cachedSites(g) != null ? '缓存' : '内置');

  static Future<List<int>?> _get(String url) async {
    final c = HttpClient()..connectionTimeout = timeout;
    try {
      final resp = await (await c.getUrl(Uri.parse(url))).close();
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>();
        return null;
      }
      final b = <int>[];
      await for (final chunk in resp) {
        b.addAll(chunk);
      }
      return b;
    } finally {
      c.close(force: true);
    }
  }

  /// 依次试每个地址（每个 3 秒），返回第一个通过 [accept] 的原始字节
  static Future<List<int>?> _first(List<String> urls, bool Function(List<int>) accept) async {
    for (final u in urls) {
      try {
        final b = await _get(u).timeout(timeout);
        if (b != null && accept(b)) return b;
        debugPrint('[km] sources $u 不可用或校验不过，换下一个');
      } catch (e) {
        debugPrint('[km] sources $u 失败：$e');
      }
    }
    return null;
  }

  /// 检查并更新。返回本次更新的组；没配置或 manifest 拿不到返回 null。
  static Future<Set<String>?> update() async {
    final urls = KmEndpoints.urls('manifest');
    if (urls.isEmpty) return null;
    final t = DateTime.now().millisecondsSinceEpoch;
    Map? manifest;
    // 时间戳参数绕开中间缓存；jsDelivr 的分支缓存由刷新脚本推送后 purge
    await _first([for (final u in urls) '$u${u.contains('?') ? '&' : '?'}t=$t'], (b) {
      try {
        final m = jsonDecode(utf8.decode(b));
        if (m is Map && m['version'] is num && m['files'] is Map) {
          manifest = m;
          return true;
        }
      } catch (_) {}
      return false;
    });
    final m = manifest;
    if (m == null) return null;
    final ver = (m['version'] as num).toInt();
    final done = <String>{};
    for (final g in groups) {
      final f = (m['files'] as Map)['$g.json'];
      final want = f is Map ? f['sha256']?.toString().toLowerCase() : null;
      if (want == null || ver <= versionOf(g)) continue;
      final b = await _first(KmEndpoints.urls(g), (b) => sha256.convert(b).toString() == want);
      final text = b == null ? null : utf8.decode(b, allowMalformed: true);
      if (text == null || _sitesOf(text) == null) {
        debugPrint('[km] sources $g 更新失败，保留${sourceOf(g)}列表');
        continue;
      }
      GStorage.site.put(_key(g), {'ver': ver, 'sha': want, 'text': text});
      updatedThisRun.add(g);
      done.add(g);
    }
    debugPrint('[km] sources manifest $ver，更新 $done');
    return done;
  }
}
