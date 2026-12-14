import 'dart:convert' show jsonDecode;

import 'package:flutter/services.dart' show rootBundle;

/// km fork：订阅入口。只在运行期读 `assets/km/endpoints.json`，代码里不写任何
/// 真实地址（常量会编进 libapp.so，换不掉也藏不住）。公开仓库里是 `<TOKEN_URL>`
/// 占位，视为「未配置」。
abstract final class KmEndpoints {
  /// 本地快照卡的伪地址：refreshProfile 经 KmHooks.fetchConfig 读打包资源
  static const snapshotUrl = 'km-asset://assets/km/snapshot/lite.sites.json';
  static const assetScheme = 'km-asset://';

  /// 订阅未配置时，精简/完整卡直接用内置 GitHub 源（`#lite`/`#full` 取 github_sources.json 的一组）
  static const builtinLiteUrl = 'km-asset://assets/km/github_sources.json#lite';
  static const builtinFullUrl = 'km-asset://assets/km/github_sources.json#full';

  static Map<String, String> _map = const {};
  static bool _loaded = false;

  static Future<void> load() async {
    if (_loaded) return;
    try {
      final raw = jsonDecode(await rootBundle.loadString('assets/km/endpoints.json'));
      if (raw is Map) {
        _map = {
          for (final e in raw.entries)
            if (e.value is String) e.key.toString(): (e.value as String).trim(),
        };
      }
    } catch (_) {}
    _loaded = true;
  }

  /// 占位或空 = 未配置（返回 null）
  static String? of(String name) {
    final v = _map[name] ?? '';
    if (v.isEmpty || v.contains('<') || !v.startsWith('http')) return null;
    return v;
  }

  static String? get manifest => of('manifest');
  static String? get remoteLite => of('lite');
  static String? get remoteFull => of('full');
  static String get lite => remoteLite ?? builtinLiteUrl;
  static String get full => remoteFull ?? builtinFullUrl;
  static String? get live => of('live');

  /// 精简/完整卡都还是内置源（订阅未配置）
  static bool get builtinOnly => remoteLite == null && remoteFull == null;

  /// 远程 lite/full 订阅（拉到后再并入 github_sources 的对象）
  static bool isMergeCard(String url) =>
      url.isNotEmpty && (url == remoteLite || url == remoteFull);

  /// 任一 km 卡（含快照、内置源）
  static bool isCardUrl(String url) =>
      url == snapshotUrl || url == builtinLiteUrl || url == builtinFullUrl || isMergeCard(url);
}
