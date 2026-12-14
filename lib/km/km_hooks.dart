import 'dart:convert' show jsonDecode;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show rootBundle;

import 'package:ds_player/http/init.dart' show T4Request;
import 'package:ds_player/km/km_convert.dart';
import 'package:ds_player/km/km_endpoints.dart';
import 'package:ds_player/km/km_sources.dart';
import 'package:ds_player/utils/storage.dart';

/// km fork 挂在上游 SiteController 上的钩子（上游文件里各只加一行调用）。
abstract final class KmHooks {
  /// 启动时的静默刷新由 KmSelfCheck 调度，上游 onInit 的 1.5s 刷新让位，免得拉两遍
  static const selfCheckOwnsStartupRefresh = true;

  static String jarKey(String profileId) => 'km:jar:$profileId';

  /// 该 profile 上次转换跳过的 jar 源数
  static int jarSkipped(String profileId) {
    final v = GStorage.site.get(jarKey(profileId));
    return v is int ? v : 0;
  }

  /// 替代 refreshProfile 里的 `T4Request.get(url)`：多认一个 km-asset:// 打包资源，
  /// `#组名` 表示一组站点：先用已校验的远程缓存（km-sources），没有再取内置 JSON 的该组
  static Future<dynamic> fetchConfig(String url) async {
    if (!url.startsWith(KmEndpoints.assetScheme)) return T4Request.get(url);
    final path = url.substring(KmEndpoints.assetScheme.length);
    final i = path.indexOf('#');
    if (i < 0) return rootBundle.loadString(path);
    final group = path.substring(i + 1);
    final cached = KmSources.cachedSites(group);
    if (cached != null) return {'sites': cached};
    final v = jsonDecode(await rootBundle.loadString(path.substring(0, i)));
    final list = v is Map ? v[group] : null;
    return {'sites': list is List ? list : const []};
  }

  /// refreshProfile 拿到配置 Map 后调用：多仓索引 → 展开；km 卡的单仓配置 → 规范化。
  /// 其它 profile 的普通单仓配置原样返回（不改上游行为）。
  static Future<Map<String, dynamic>> convert(String profileId, String url, Map<String, dynamic> data) async {
    final isIndex = data['sites'] is! List && data['urls'] is List;
    if (!isIndex && !KmEndpoints.isCardUrl(url)) return data;
    final r = isIndex ? await KmConvert.expand(data, url, T4Request.get) : KmConvert.normalizeSingle(data, url);
    GStorage.site.put(jarKey(profileId), r.jarSkipped);
    debugPrint('[km] convert $profileId: sites=${(r.config['sites'] as List).length} '
        'jar=${r.jarAccepted}(跳过${r.jarSkipped}) other=${r.otherSkipped} repos=${r.repos} failed=${r.reposFailed}');
    return r.config;
  }
}
