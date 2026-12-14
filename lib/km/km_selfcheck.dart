import 'dart:async' show unawaited;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:get/get.dart';

import 'package:ds_player/km/km_endpoints.dart';
import 'package:ds_player/km/km_hooks.dart';
import 'package:ds_player/km/km_modules.dart';
import 'package:ds_player/km/km_sources.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/site/site_checker.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/t4/live_profiles.dart';
import 'package:ds_player/utils/platform_utils.dart';
import 'package:ds_player/utils/storage.dart';

/// 四卡
enum KmCard { lite, full, live, snapshot }

extension KmCardX on KmCard {
  String get label => switch (this) {
        KmCard.lite => '① 精简最新版',
        KmCard.full => '② 完整备线',
        KmCard.live => '③ 直播精简版',
        KmCard.snapshot => '④ 本地已验证快照',
      };

  /// 配置地址（未配置返回 null；直播卡是 m3u 地址）
  String? get url => switch (this) {
        KmCard.lite => KmEndpoints.lite,
        KmCard.full => KmEndpoints.full,
        KmCard.live => KmEndpoints.live,
        KmCard.snapshot => KmEndpoints.snapshotUrl,
      };

  /// 对应的远程列表组（km-sources 的 lite.json / full.json）
  String? get group => switch (this) { KmCard.lite => 'lite', KmCard.full => 'full', _ => null };
}

/// km fork 启动自检（GetxService，runApp 之后后台跑，不阻塞首页）。
///
/// 1. 列表：KmSources 拉 km-sources 的 manifest（镜像依次试，每个 3s），版本更新且 sha256
///    校验通过才替换精简/完整卡；失败保留上次缓存，再不行用内置源。
/// 2. 速度：复用 SiteChecker 的 quick 模式（只测首页），当前卡按缓存排序的前 20 个站
///    并发探测（手机 8 / 电视 4，单步 5s，慢阈值 2.5s），最快可用的设为当前源
///    （用户手动换过源就不动）。
/// 3. 有效性：404/超时/空结果=失效；连续 2 次失效自动禁用，恢复后自动解禁；
///    前 20 个里 ≥80% 失效或整卡拉不下来 → 切完整备线。
/// 结果存在 Hive（site box，`km:` 前缀），下次启动先按缓存排序，再后台复检。
class KmSelfCheck extends GetxService {
  static KmSelfCheck get to => Get.find();

  static const probeTop = 20;
  static const probeStepTimeoutSec = 5;
  static const probeSlowMs = 2500;
  static const deadRatioToFallback = 0.8;
  static const autoDisableStreak = 2;

  // ---- 状态（Obx 读）----
  final phase = ''.obs; // 当前阶段文字
  final detail = ''.obs; // 结果/进度
  final running = false.obs;
  final activeCard = Rxn<KmCard>();
  final listInfo = ''.obs; // 当前卡的列表版本与来源（远程/缓存/内置）
  final autoPickOn = true.obs; // 启动自动选最快源（手动换源后自动关）

  SiteController get _sc => SiteController.to;

  // ---- 存储（GStorage.site，km: 前缀；不新开 box）----
  static const _kInited = 'km:inited';
  static const _kProbe = 'km:probe';
  static const _kAutoPicked = 'km:autoPickedKey';
  static const _kUserPicked = 'km:userPicked';
  static const _kAutoDisabled = 'km:autoDisabled';

  Map<String, dynamic> get _probeCache {
    final v = GStorage.site.get(_kProbe);
    return v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};
  }

  SourceProfile? profileOf(KmCard c) {
    final u = c.url;
    if (u == null || c == KmCard.live) return null;
    return _sc.profiles.firstWhereOrNull((p) => p.url == u);
  }

  int siteCount(KmCard c) {
    final p = profileOf(c);
    return p == null ? 0 : _sc.profileSiteCount(p.id);
  }

  int jarSkipped(KmCard c) {
    final p = profileOf(c);
    return p == null ? 0 : KmHooks.jarSkipped(p.id);
  }

  KmCard? _cardOfActive() {
    final id = _sc.activeProfileId.value;
    return KmCard.values.firstWhereOrNull((c) => profileOf(c)?.id == id);
  }

  void _set(String p, [String d = '']) {
    phase.value = p;
    detail.value = d;
    debugPrint('[km] $p $d');
  }

  // ---------------- 入口 ----------------

  Future<void> start() async {
    if (running.value) return;
    running.value = true;
    try {
      unawaited(KmModules.ensureExtracted());
      // 让首页先出第一帧
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await KmEndpoints.load();
      await KmSources.init();
      _set('准备四卡');
      await _ensureCards();
      _ensureLive();

      _refreshListInfo();
      if (KmEndpoints.urls('manifest').isEmpty) {
        _set('内置 GitHub 源', '精简 ${siteCount(KmCard.lite)} · 完整 ${siteCount(KmCard.full)}');
      } else {
        _set('检查列表');
        final done = await KmSources.update();
        if (done == null) {
          _set('离线', '列表检查失败，用${KmSources.sourceOf('lite')}列表');
        } else {
          for (final c in [KmCard.lite, KmCard.full]) {
            final p = profileOf(c);
            if (p != null && done.contains(c.group)) await _sc.refreshProfile(p.id);
          }
          _set(done.isEmpty ? '列表已是最新' : '列表已更新',
              '精简 ${siteCount(KmCard.lite)} · 完整 ${siteCount(KmCard.full)}');
        }
      }
      // 还在快照上（首启或之前离线）且精简卡已就绪 → 无感切到精简卡
      if (_cardOfActive() == KmCard.snapshot && siteCount(KmCard.lite) > 0) await _activate(KmCard.lite);
      await probeActive();
    } catch (e, s) {
      _set('自检出错', '$e');
      debugPrint('[km] selfcheck error: $e\n$s');
    } finally {
      activeCard.value = _cardOfActive();
      _refreshListInfo();
      running.value = false;
    }
  }

  /// 首次启动零配置：登记四卡，先用快照让首页可用，lite 拉到后再切过去
  Future<void> _ensureCards() async {
    final snap = _sc.kmEnsureProfile(KmEndpoints.snapshotUrl, KmCard.snapshot.label);
    // 快照是打包资源，每次启动重读一遍（很便宜，且 APK 升级后自动换新）
    await _sc.refreshProfile(snap.id);
    for (final c in [KmCard.lite, KmCard.full]) {
      final u = c.url;
      if (u == null) continue;
      final p = _sc.kmEnsureProfile(u, c.label);
      // 内置源也是打包资源：每次启动重读（APK 升级后自动换新）
      if (u.startsWith(KmEndpoints.assetScheme)) await _sc.refreshProfile(p.id);
    }
    if (GStorage.site.get(_kInited) != true) {
      GStorage.site.put(_kInited, true);
      final hasLite = siteCount(KmCard.lite) > 0;
      await _activate(hasLite ? KmCard.lite : KmCard.snapshot);
    }
    activeCard.value = _cardOfActive();
  }

  /// 直播卡：登记到手动电视源列表；用户没有自己启用的电视源时启用它
  void _ensureLive() {
    final u = KmCard.live.url;
    if (u == null) return;
    final list = LiveProfiles.list();
    if (!list.any((p) => p.url == u)) {
      LiveProfiles.save([...list, (name: KmCard.live.label, url: u, ua: '', epg: '')]);
    }
    if (LiveProfiles.activeUrl.isEmpty) LiveProfiles.activate(u);
  }

  /// 状态条：当前卡的列表版本与来源
  void _refreshListInfo() {
    final c = _cardOfActive();
    final g = c?.group;
    listInfo.value = c == KmCard.snapshot
        ? '快照 · 内置'
        : g == null
            ? ''
            : '列表 ${KmSources.versionOf(g)} · ${KmSources.sourceOf(g)}';
  }

  Future<void> _activate(KmCard c) async {
    final p = profileOf(c);
    if (p == null) return;
    await _sc.activateProfile(p.id);
    activeCard.value = c;
    _refreshListInfo();
  }

  /// 四卡面板手动切卡（直播卡单独处理）
  Future<void> switchCard(KmCard c) async {
    if (c == KmCard.live) {
      final u = c.url;
      if (u != null) LiveProfiles.activate(u);
      return;
    }
    final p = profileOf(c);
    if (p == null) return;
    if (_sc.profileSiteCount(p.id) == 0) {
      _set('拉取${c.label}');
      await _sc.refreshProfile(p.id);
    }
    await _activate(c);
    unawaited(probeActive());
  }

  Future<void> _fallbackToFull(String why) async {
    final full = profileOf(KmCard.full);
    if (full == null || _cardOfActive() == KmCard.full) return;
    _set('$why，切到完整备线');
    if (_sc.profileSiteCount(full.id) == 0) {
      final ok = await _sc.refreshProfile(full.id);
      if (!ok || _sc.profileSiteCount(full.id) == 0) {
        _set('完整备线也不可用', '保留当前卡');
        return;
      }
    }
    await _activate(KmCard.full);
  }

  // ---------------- 速度 + 有效性 ----------------

  /// 排序键：缓存里 healthy 在前按耗时，未测居中，失效垫底
  int _rank(Map<String, dynamic> cache, String key) {
    final e = cache[key];
    if (e is! Map) return 50000;
    final ok = e['ok'] == true;
    final ms = (e['ms'] as num?)?.toInt() ?? 50000;
    return ok ? ms : 100000 + ms;
  }

  /// 当前卡的接口源（不含手动/本地/Web 源）
  List<T4Site> _cardSites() {
    // fromProfile 在上游恒空，用「非手动/本地」判定接口源
    return _sc.sites.where((s) => !SiteController.isManualOrLocalSite(s) && !s.isWeb).toList();
  }

  bool get _userPicked {
    if (GStorage.site.get(_kUserPicked) == true) return true;
    final auto = GStorage.site.get(_kAutoPicked)?.toString();
    final cur = _sc.current.value?.key;
    // 上次是我们自动选的，现在不一样了 → 用户手动换过
    if (auto != null && cur != null && cur != auto && _sc.sites.any((s) => s.key == auto)) {
      GStorage.site.put(_kUserPicked, true);
      return true;
    }
    return false;
  }

  /// 读一次存储状态给 UI（不要在 build 里调，_userPicked 可能写存储）
  void syncAutoPick() => autoPickOn.value = !_userPicked;

  /// 开：清掉「用户手动选过」标记并重新自检；关：保留当前源，不再自动换
  void setAutoPick(bool on) {
    if (on) {
      GStorage.site.delete(_kUserPicked);
      GStorage.site.delete(_kAutoPicked);
      autoPickOn.value = true;
      if (!running.value) start();
    } else {
      GStorage.site.put(_kUserPicked, true);
      autoPickOn.value = false;
    }
  }

  void _autoPick(T4Site s) {
    if (_userPicked) return;
    _sc.setCurrent(s);
    GStorage.site.put(_kAutoPicked, s.key);
  }

  Future<void> probeActive({bool allowFallback = true}) async {
    final sites = _cardSites();
    if (sites.isEmpty) {
      _set('当前卡没有可用源');
      if (allowFallback && _cardOfActive() != null) await _fallbackToFull('当前卡为空');
      return;
    }
    final cache = _probeCache;
    sites.sort((a, b) => _rank(cache, a.key).compareTo(_rank(cache, b.key)));
    // 先按缓存选，首页立刻可用
    final cachedBest = sites.firstWhereOrNull(
        (s) => (cache[s.key] as Map?)?['ok'] == true && !_sc.isSiteDisabled(s.key));
    if (cachedBest != null) _autoPick(cachedBest);

    final targets = sites.take(probeTop).toList();
    final total = targets.length;
    _set('测速', '0/$total');
    final results = await SiteChecker.run(
      sites: targets,
      options: SiteCheckOptions(
        mode: SiteCheckMode.quick,
        concurrency: PlatformUtils.isTv ? 4 : 8,
        stepTimeoutSec: probeStepTimeoutSec,
        slowMs: probeSlowMs,
      ),
      onProgress: (d, t) => detail.value = '$d/$t',
    );
    if (results == null) {
      _set('测速跳过', '源检测页正在运行');
      return;
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final autoDisabled = ((GStorage.site.get(_kAutoDisabled) as List?) ?? const []).map((e) => e.toString()).toSet();
    final toDisable = <String>[], toEnable = <String>[];
    var dead = 0, judged = 0;
    for (final r in results) {
      if (r.verdict == SiteVerdict.notSupported) continue; // 引擎没装，不算失效
      judged++;
      final ok = r.verdict == SiteVerdict.healthy || r.verdict == SiteVerdict.partial;
      final prev = cache[r.siteKey] is Map ? cache[r.siteKey] as Map : const {};
      final streak = ok ? 0 : ((prev['fail'] as num?)?.toInt() ?? 0) + 1;
      cache[r.siteKey] = {'ok': ok, 'ms': r.costMs, 'at': now, 'fail': streak};
      if (!ok) {
        dead++;
        if (streak >= autoDisableStreak && !_sc.isSiteDisabled(r.siteKey)) {
          toDisable.add(r.siteKey);
          autoDisabled.add(r.siteKey);
        }
      } else if (autoDisabled.remove(r.siteKey)) {
        toEnable.add(r.siteKey); // 只解禁我们自己禁的，不碰用户手动禁用
      }
    }
    GStorage.site.put(_kProbe, cache);
    GStorage.site.put(_kAutoDisabled, autoDisabled.toList());
    if (toDisable.isNotEmpty) _sc.disableSites(toDisable);
    if (toEnable.isNotEmpty) _sc.enableSites(toEnable);

    final healthy = results
        .where((r) => r.verdict == SiteVerdict.healthy || r.verdict == SiteVerdict.partial)
        .sortedBy<num>((r) => r.costMs)
        .toList();
    final best = healthy.isEmpty ? null : sites.firstWhereOrNull((s) => s.key == healthy.first.siteKey);
    if (best != null) _autoPick(best);

    if (allowFallback && judged > 0 && dead / judged >= deadRatioToFallback && _cardOfActive() != KmCard.full) {
      await _fallbackToFull('当前卡 $dead/$judged 失效');
      if (_cardOfActive() == KmCard.full) await probeActive(allowFallback: false);
      return;
    }
    syncAutoPick();
    _set(
      '自检完成',
      best == null
          ? '可用 0/$judged'
          : '可用 ${healthy.length}/$judged · 最快 ${best.name} ${healthy.first.costMs}ms'
              '${_userPicked ? '（保留你选的源）' : ''}',
    );
  }
}
