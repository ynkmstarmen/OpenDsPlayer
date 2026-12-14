import 'dart:convert' show jsonDecode;

import 'package:ds_player/km/km_convert.dart';
import 'package:ds_player/km/km_endpoints.dart';
import 'package:ds_player/km/km_hooks.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('decode: 纯 JSON / 前缀 base64 / 图片尾部 base64 / AES 不支持', () {
    expect(KmConvert.decode('{"sites":[]}')?['sites'], isEmpty);
    // base64('{"sites":[]}') = eyJzaXRlcyI6W119
    expect(KmConvert.decode('abcdEFGH**eyJzaXRlcyI6W119')?['sites'], isEmpty);
    expect(KmConvert.decode('\u0089PNG...garbage**eyJzaXRlcyI6W119')?['sites'], isEmpty);
    expect(KmConvert.decode('2423abcdef'), isNull);
  });

  test('expand: 多仓展开、嵌套一层、相对地址按仓补全、jar 收录（仓级 spider 相对地址）/无 spider 跳过、去重', () async {
    final repos = <String, dynamic>{
      'https://a.com/x/a.json': {
        'spider': './jar/s.jar;md5;0123456789abcdef0123456789abcdef',
        'sites': [
          {'key': 'k1', 'name': 'CMS', 'type': 1, 'api': 'https://cms.com/api.php/provide/vod'},
          {'key': 'k2', 'name': 'JS', 'type': 3, 'api': './js/a.js'},
          {'key': 'k3', 'name': 'JAR', 'type': 3, 'api': 'csp_XBPQ'},
        ],
      },
      'https://b.com/idx.json': {
        'urls': [
          {'name': 'c', 'url': 'https://c.com/c.json'},
        ],
      },
      'https://c.com/c.json': {
        'sites': [
          {'key': 'dup', 'name': 'CMS', 'type': 1, 'api': 'https://cms.com/api.php/provide/vod'},
          {'key': 'py', 'name': 'PY', 'type': 3, 'api': 'https://c.com/p.py'},
          {'key': 'j2', 'name': 'JAR-无spider', 'type': 3, 'api': 'csp_Bili'},
        ],
      },
    };
    final r = await KmConvert.expand(
      {
        'urls': [
          {'name': 'a', 'url': 'https://a.com/x/a.json'},
          {'name': 'b', 'url': 'https://b.com/idx.json'},
          {'name': 'dead', 'url': 'https://dead.com/404.json'},
        ],
      },
      'https://index.com/lite.json',
      (u) async => repos[u],
      extra: [
        {'name': 'gh', 'type': 1, 'api': 'https://gh.com/api.php/provide/vod'},
      ],
    );
    final sites = (r.config['sites'] as List).cast<Map>();
    expect(r.jarSkipped, 1);
    expect(r.jarAccepted, 1);
    expect(r.reposFailed, 1);
    expect(sites.length, 5); // CMS(去重) + JS + JAR + PY + gh
    expect(sites.any((s) => s['api'] == 'csp_XBPQ@https://a.com/x/jar/s.jar;md5;0123456789abcdef0123456789abcdef'), isTrue);
    expect(sites.any((s) => s['api'] == 'https://a.com/x/js/a.js'), isTrue);
    expect(sites.every((s) => (s['key'] as String).startsWith('km_')), isTrue);
  });

  test('内置 GitHub 源：lite 10 / full 96，快照 106 条且 key 与转换层一致', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final lite = await KmHooks.fetchConfig(KmEndpoints.builtinLiteUrl) as Map;
    final full = await KmHooks.fetchConfig(KmEndpoints.builtinFullUrl) as Map;
    expect((lite['sites'] as List).length, 10);
    expect((full['sites'] as List).length, 96);
    final snap = jsonDecode(await KmHooks.fetchConfig(KmEndpoints.snapshotUrl) as String) as Map;
    final keys = {for (final s in snap['sites'] as List) (s as Map)['key']};
    expect(keys.length, 106);
    final conv = KmConvert.normalizeSingle(lite, KmEndpoints.builtinLiteUrl).config['sites'] as List;
    expect(conv.every((s) => keys.contains((s as Map)['key'])), isTrue);
  });

  test('endpoints：lite/full/manifest 各两个镜像（jsDelivr 主、raw 备），live 占位视为未配置', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await KmEndpoints.load();
    for (final g in ['manifest', 'lite', 'full']) {
      final u = KmEndpoints.urls(g);
      expect(u.length, 2);
      expect(u.first, startsWith('https://cdn.jsdelivr.net/gh/ynkmstarmen/OpenDsPlayer@km-sources/'));
      expect(u.last, startsWith('https://raw.githubusercontent.com/ynkmstarmen/OpenDsPlayer/km-sources/'));
    }
    expect(KmEndpoints.live, isNull);
    expect(KmEndpoints.lite, KmEndpoints.builtinLiteUrl);
  });
}
