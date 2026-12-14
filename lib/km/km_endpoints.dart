import 'dart:convert' show jsonDecode;

import 'package:flutter/services.dart' show rootBundle;

/// km fork：远程源列表入口。只在运行期读 `assets/km/endpoints.json`，代码里不写地址。
/// 每项可以是一个地址或地址数组（依次尝试）；占位、空或非 http 的值视为未配置。
abstract final class KmEndpoints {
  /// 本地快照卡的伪地址：refreshProfile 经 KmHooks.fetchConfig 读打包资源
  static const snapshotUrl = 'km-asset://assets/km/snapshot/lite.sites.json';
  static const assetScheme = 'km-asset://';

  /// 精简/完整卡的固定地址（profile 不随远程地址变化，历史/收藏/测速缓存不丢）：
  /// fetchConfig 先读已校验的远程缓存（KmSources），没有再读内置 github_sources.json 的一组
  static const builtinLiteUrl = 'km-asset://assets/km/github_sources.json#lite';
  static const builtinFullUrl = 'km-asset://assets/km/github_sources.json#full';

  static Map<String, List<String>> _map = const {};
  static bool _loaded = false;

  static Future<void> load() async {
    if (_loaded) return;
    try {
      final raw = jsonDecode(await rootBundle.loadString('assets/km/endpoints.json'));
      if (raw is Map) {
        _map = {
          for (final e in raw.entries)
            e.key.toString(): [
              for (final v in (e.value is List ? e.value as List : [e.value]))
                if (v is String && v.trim().startsWith('http') && !v.contains('<')) v.trim(),
            ],
        };
      }
    } catch (_) {}
    _loaded = true;
  }

  /// 某项的全部可用地址（主地址在前）
  static List<String> urls(String name) => _map[name] ?? const [];

  static String? of(String name) {
    final l = urls(name);
    return l.isEmpty ? null : l.first;
  }

  static String get lite => builtinLiteUrl;
  static String get full => builtinFullUrl;
  static String? get live => of('live');

  /// 任一 km 卡（快照、精简、完整）
  static bool isCardUrl(String url) => url == snapshotUrl || url == builtinLiteUrl || url == builtinFullUrl;
}
