import 'dart:convert' show JsonEncoder, jsonEncode;
import 'dart:io' show Directory, File;
import 'dart:async' show unawaited;

import 'package:ds_player/km/km_jar.dart';
import 'package:ds_player/utils/json_utils.dart';

import 'package:ds_player/http/init.dart' show T4Request;
import 'package:ds_player/km/km_hooks.dart'; // km fork
import 'package:ds_player/models/common/custom_tab.dart';
import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/services/log/audit_log.dart';
import 'package:ds_player/services/py_plugin/py_plugin_manager.dart';
import 'package:ds_player/services/py_plugin/py_source_store.dart';
import 'package:ds_player/services/drpy3/drpy3_source_store.dart';
import 'package:ds_player/services/drpy3/drpy3_spider_client.dart';
import 'package:ds_player/services/qjs_plugin/dr2_source_store.dart';
import 'package:ds_player/services/qjs_plugin/qjs_source_store.dart';
import 'package:ds_player/services/web/web_source_store.dart';
import 'package:ds_player/services/t4/parse_manager.dart' show ParseManager;
import 'package:ds_player/utils/site_backup.dart';
import 'package:ds_player/utils/site_trash.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:collection/collection.dart';

import 'package:ds_player/utils/storage_key.dart';
import 'package:ds_player/utils/url_normalize.dart';
import 'package:get/get.dart';

/// 当前源三元组（key+api+ext）——详情/收藏/历史必须携带，换源回跳不污染当前源
class SiteTuple {
  final String key;
  final String api;
  final String ext;

  /// 源类型（py-online/qjs-online/drpy3-online/cms…，缺失回落 't4'）。
  /// 书架/收藏等离线条目重建 T4Site 时靠它走对执行通道——缺失会让 py 源
  /// 降级成 t4 走 HTTP 通道必挂（七猫书源下载全灭实锤 2026-10-10）
  final String sourceType;
  const SiteTuple({
    required this.key,
    required this.api,
    this.ext = '',
    this.sourceType = 't4',
  });

  Map<String, dynamic> toMap() => {
    'key': key,
    'api': api,
    'ext': ext,
    'sourceType': sourceType,
  };

  factory SiteTuple.fromMap(Map map) => SiteTuple(
    key: map['key']?.toString() ?? '',
    api: map['api']?.toString() ?? '',
    ext: map['ext']?.toString() ?? '',
    sourceType: map['sourceType']?.toString() ?? 't4',
  );
}

/// 多配置接口（docs/t4/SOURCE-PROFILE.md）：一份配置 URL 一个 profile，
/// 单选启用、整体切换；手动添加源不属于任何 profile，切换时保留。
class SourceProfile {
  final String id; // 'manual_<ms>' 或 url 的 md5 前 8 位
  final String name; // 默认取 url host，可改
  final String url; // 配置 JSON 地址（空 = 纯手动 profile）
  final bool enabled; // 当前启用（全局有且仅一个 true）
  final int lastRefresh; // 上次刷新时间戳（ms）

  SourceProfile({
    required this.id,
    required this.name,
    this.url = '',
    this.enabled = false,
    this.lastRefresh = 0,
  });

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'url': url,
    'enabled': enabled,
    'lastRefresh': lastRefresh,
  };

  factory SourceProfile.fromMap(Map map) => SourceProfile(
    id: map['id']?.toString() ?? '',
    name: map['name']?.toString() ?? '',
    url: map['url']?.toString() ?? '',
    enabled: map['enabled'] == true,
    lastRefresh: map['lastRefresh'] is int ? map['lastRefresh'] as int : 0,
  );

  SourceProfile copyWith({
    String? name,
    String? url,
    bool? enabled,
    int? lastRefresh,
  }) => SourceProfile(
    id: id,
    name: name ?? this.name,
    url: url ?? this.url,
    enabled: enabled ?? this.enabled,
    lastRefresh: lastRefresh ?? this.lastRefresh,
  );
}

/// 源管理 + 全局当前源（Get.put 全局单例）
class SiteController extends GetxController {
  static SiteController get to => Get.find();

  /// 合成视图：当前启用 profile 的站点 + 手动添加源（由 _rebuildSites 重建）
  final sites = <T4Site>[].obs;
  final current = Rxn<T4Site>();

  /// 首页源 key（空 = 跟随点播当前源；设置-源管理 配置，点播换源不影响首页）
  final homeSiteKey = Rxn<String>();

  /// 多配置 profiles（有序，ReorderableListView 展示）
  final profiles = <SourceProfile>[].obs;
  final activeProfileId = ''.obs;

  /// 「不使用接口」哨兵 id：选中后 activeProfile 为 null，_rebuildSites
  /// 只保留手动/本地源（点播、聚合搜索等下游全部自动跟随）。
  static const noneProfileId = '__none__';

  /// 当前处于「不使用接口」模式
  bool get isNoProfileMode => activeProfileId.value == noneProfileId;

  /// 源级启用/禁用（SOURCE-CHECK-DESIGN §3.2，D7）：独立键集存 site box，
  /// **不进 T4Site**——接口源被 refreshProfile 整体覆盖、合成视图
  /// _rebuildSites 重建频繁，字段化必丢；键集按 key 存天然跨刷新稳定。
  /// 落 site box 使其自动进 SiteBackup 快照（禁用态属源配置的一部分）；
  /// 独立直写点按 liveProfiles 范式同步触发 SiteBackup.save()。
  static const _disabledKeysKey = 'disabledSiteKeys';

  /// 禁用 key 集（内存 Rx：源管理页灰显/检测页批量操作响应式刷新）
  final disabledKeys = <String>{}.obs;

  /// 从 site box 读禁用集（onInit 装载 + 单测直入共用）
  Set<String> readDisabledKeysFromBox() =>
      (GStorage.site.get(_disabledKeysKey) as List?)
          ?.whereType<String>()
          .toSet() ??
      const {};

  bool isSiteDisabled(String key) => disabledKeys.contains(key);

  /// 用户可选源 = 全量 sites − 禁用集（§五消费点矩阵统一口径：
  /// 换源/首页/搜索/自定义 tab 全走它；源管理页与检测页不过滤）
  List<T4Site> get activeSites =>
      sites.whereNot((s) => disabledKeys.contains(s.key)).toList();

  void disableSites(Iterable<String> keys) => _setDisabledKeys(keys, true);

  void enableSites(Iterable<String> keys) => _setDisabledKeys(keys, false);

  void _setDisabledKeys(Iterable<String> keys, bool disabled) {
    final changed = keys
        .where(
          (k) =>
              k.isNotEmpty &&
              (disabled ? !disabledKeys.contains(k) : disabledKeys.contains(k)),
        )
        .toList();
    if (changed.isEmpty) return;
    disabled ? disabledKeys.addAll(changed) : disabledKeys.removeAll(changed);
    disabledKeys.refresh();
    _persistDisabledKeys();
    Audit.log(
      disabled ? 'site.disable' : 'site.enable',
      after: {'count': '${changed.length}'},
    );
    // 首页源被禁用 → 回落跟随点播（§3.2 回落集扩 activeSites；
    // _rebuildSites 校正是启动链兜底，这里是运行期即时回落）
    if (disabled && disabledKeys.contains(homeSiteKey.value)) {
      setHomeSiteKey(null);
    }
  }

  void _persistDisabledKeys() {
    GStorage.site.put(_disabledKeysKey, disabledKeys.toList());
    // 禁用状态属源配置的一部分：独立直写点同步快照（§3.2）
    SiteBackup.save();
  }

  /// Web 源「默认全屏打开」key 集（2026-10-19）：**不进 T4Site**——理由
  /// 同 disabledKeys（接口源 refreshProfile 整体覆盖字段、合成视图频繁
  /// 重建）；按 key 存天然跨刷新稳定，且落 site box 自动进 SiteBackup。
  /// 仅对 isWeb 源有语义（WebPane 挂载时读取），非 Web 源即便误入集也不生效。
  static const _webFullscreenKeysKey = 'webFullscreenDefaultKeys';

  /// 默认全屏的 Web 源 key 集（Rx：菜单开关/源管理徽标响应式）
  final webFullscreenKeys = <String>{}.obs;

  /// 从 site box 读（onInit 装载 + 单测直入共用）
  Set<String> readWebFullscreenKeysFromBox() =>
      (GStorage.site.get(_webFullscreenKeysKey) as List?)
          ?.whereType<String>()
          .toSet() ??
      const {};

  /// 该源是否「切过去就自动全屏」
  bool isWebFullscreenDefault(String key) => webFullscreenKeys.contains(key);

  /// 设置/取消某源的默认全屏。返回值 = 是否真的发生了变更（幂等）
  bool setWebFullscreenDefault(String key, bool on) {
    if (key.isEmpty) return false;
    if (on == webFullscreenKeys.contains(key)) return false;
    on ? webFullscreenKeys.add(key) : webFullscreenKeys.remove(key);
    webFullscreenKeys.refresh();
    GStorage.site.put(_webFullscreenKeysKey, webFullscreenKeys.toList());
    SiteBackup.save(); // 独立直写点同步快照（同 disabledKeys 范式）
    Audit.log('site.web_fullscreen', after: {'key': key, 'on': '$on'});
    return true;
  }

  // 旧版配置 URL 列表（迁移后清空，保留字段兼容旧数据读取）
  final configUrls = <String>[].obs;

  @override
  void onInit() {
    super.onInit();
    homeSiteKey.value = GStorage.site.get('homeSiteKey')?.toString();
    if ((homeSiteKey.value ?? '').isEmpty) homeSiteKey.value = null;
    _restoreFromBackupIfNeeded();
    disabledKeys.addAll(readDisabledKeysFromBox());
    webFullscreenKeys.addAll(readWebFullscreenKeysFromBox());
    _loadFromDb();
    // 启动时后台静默刷新当前 profile（不阻塞 UI，失败静默）
    // 错峰（PERF B2-4）：网络拉取 + 三重 JSON 往返是首帧后最重的活，
    // 延迟 1.5s 避开首屏图片解码高峰（冷启动后 1-2s 滑动掉帧的主源）
    // km fork：启动刷新改由 KmSelfCheck 调度（否则同一份配置拉两遍）
    if (!KmHooks.selfCheckOwnsStartupRefresh) {
      Future<void>.delayed(
        const Duration(milliseconds: 1500),
        silentRefreshActive,
      );
    }
    // sdcard 五路本地源扫描入库（py 未授权/非 Android 静默跳过，§6.5；
    // qjs QJS-PLUGIN-DESIGN §6.2；dr2 DR2-OPT-DESIGN W10；dr3 APK接入指南
    // §5.3；web WEB-SOURCE-DESIGN §3.2）。批量窗口（PERF B2 余项）：
    // N 条增量落盘合并为 1 次
    Future<void>.microtask(
      () => suspendPersistDuring(
        () => Future.wait([
          syncPyLocalSources(),
          syncQjsLocalSources(),
          syncDr2LocalSources(),
          syncDrpy3LocalSources(),
          syncWebLocalSources(),
        ]),
      ),
    );
    // 回收站 30 天超期清理（SOURCE-CHECK-DESIGN §3.3；静默，失败无感）
    Future<void>.microtask(SiteTrash.cleanupExpired);
  }

  /// 本地源失效清理（2026-09-19 todo4#3 用户拍板）：扫描完成后，sdcard 上
  /// 文件已删除的本地源条目移除——「明知道源不存在但换源弹层还能选」
  /// 不可接受。G4 两道闸（BACKUP-RESTORE-DESIGN §四，防 sdcard/USB 未挂载
  /// 误删全部本地源）：①扫描根目录不存在 → 视为「不可判定」跳过剪枝；
  /// ②真剪枝延迟一次会话——本轮只写 `prunedSitesPending` 标记 + 日志，
  /// 下次启动确认仍缺才删；用户把文件放回去（重插 USB 等）或源管理
  /// 「保留」即自动/手动解除标记。homeSiteKey 指向被清源时一并清除。
  /// public + 全参数化 = 单测三分支直入（test/backup_service_test.dart）。
  static const _prunedPendingKey = 'prunedSitesPending';

  /// 当前待删除标记（源管理横幅用）
  Set<String> get prunedSitesPending =>
      (GStorage.site.get(_prunedPendingKey) as List?)
          ?.whereType<String>()
          .toSet() ??
      const {};

  /// 用户主动保留：清除全部待删除标记（源管理横幅「全部保留」）
  void retainPendingPrunedSites() {
    GStorage.site.delete(_prunedPendingKey);
  }

  /// 清除单个 key 的剪枝待删标记（R5 恢复×剪枝对齐：回收站恢复即「用户
  /// 明确要这个源」，给足宽限；勿全清其他 key）
  void clearPrunedPending(String key) {
    final pending = prunedSitesPending;
    if (!pending.contains(key)) return;
    final next = {...pending}..remove(key);
    if (next.isEmpty) {
      GStorage.site.delete(_prunedPendingKey);
    } else {
      GStorage.site.put(_prunedPendingKey, next.toList());
    }
  }

  // ignore: avoid_catches_without_on_clauses
  void pruneMissingLocalSites({
    required bool Function(T4Site) isLocalOf,
    required bool Function(String key) isKeyOf,
    required Set<String> scannedKeys,
    required String tag,
    required Directory scanRoot,
  }) {
    // 闸一：扫描根目录不存在（sdcard/USB 未挂载）→ 跳过（非用户删除）
    try {
      if (!scanRoot.existsSync()) return;
    } catch (_) {
      return; // stat 失败同样视为不可判定
    }
    final staleKeys = sites
        .where((s) => isLocalOf(s) && !scannedKeys.contains(s.key))
        .map((s) => s.key)
        .toSet();
    final pending = prunedSitesPending;
    if (staleKeys.isEmpty && pending.isEmpty) return;
    // 上轮已标记且本轮确认仍缺 → 真删
    final toDelete = staleKeys.where(pending.contains).toList();
    // 闸二写回：仍缺失且未删的 + 其他路的标记（pending 四路共用一个键，
    // 本路域内已恢复/已删的自然移除，其他路的不动）
    final nextPending = {
      for (final k in staleKeys)
        if (!toDelete.contains(k)) k,
      for (final k in pending)
        if (!isKeyOf(k)) k,
    };
    if (nextPending.isEmpty) {
      GStorage.site.delete(_prunedPendingKey);
    } else {
      GStorage.site.put(_prunedPendingKey, nextPending.toList());
    }
    final newlyMarked = staleKeys.where((k) => !pending.contains(k)).toList();
    if (newlyMarked.isNotEmpty) {
      debugPrint(
        '[$tag] ${newlyMarked.length} local sites missing, '
        'marked pending prune (next launch confirms): $newlyMarked',
      );
    }
    for (final key in toDelete) {
      debugPrint('[$tag] prune missing local site: $key');
      removeSite(key);
      if (homeSiteKey.value == key) homeSiteKey.value = null;
    }
  }

  /// 扫描本地 QJS 源目录（spider/js/，Android sdcard / 桌面 appSupport
  /// 同构——PC-PLUGIN-DESIGN §4.7），新文件直接入库（名称=文件名带 (JS)
  /// 后缀）；文件变化按 mtime+size 刷新 api（worker 每次原样读盘，
  /// 无需 sha 缓存）；目录上被删文件对应条目自动清理（2026-09-19 todo4#3）。
  Future<void> syncQjsLocalSources() async {
    try {
      // scanRoot 先取并兜失效回落（path_provider 不可用的测试环境不再
      // 打 sync failed 噪音日志；不存在目录 → prune 跳过）
      final scanRoot = await QjsSourceStore.localDir().catchError(
        (_) => Directory('dsplayer_local_unavailable'),
      );
      final scanned = await QjsSourceStore.scanLocalSites();
      pruneMissingLocalSites(
        isLocalOf: (s) => QjsSourceStore.isLocalKey(s.key),
        isKeyOf: QjsSourceStore.isLocalKey,
        scannedKeys: scanned.map((s) => s.key).toSet(),
        tag: 'qjs_local',
        scanRoot: scanRoot,
      );
      if (scanned.isEmpty) return;
      debugPrint('[qjs_local] scanned ${scanned.length}');
      // 收录链×回收站互斥（R1-B 目录即名单）：在回收站中的源跳过收录，
      // 恢复即出站自动放行
      final trashed = await SiteTrash.trashedSafeKeys();
      for (final site in scanned) {
        if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
        final existing = sites.firstWhereOrNull((s) => s.key == site.key);
        if (existing == null) {
          addSite(site);
        } else if (existing.api != site.api || existing.name != site.name) {
          // 文件路径/名变了（同 key：文件名即 key）：刷新 api/name，保留用户 ext
          updateSite(
            T4Site(
              key: existing.key,
              name: site.name,
              api: site.api,
              ext: existing.ext,
              searchable: existing.searchable,
              quickSearch: existing.quickSearch,
              filterable: existing.filterable,
              mergeList: existing.mergeList,
              icon: existing.icon,
              category: existing.category,
              sourceType: existing.sourceType,
              moreActions: existing.moreActions,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('[qjs_local] sync failed: $e');
    }
  }

  /// 扫描本地 dr2 规则源目录（spider/dr2/，Android sdcard / 桌面 appSupport
  /// 同构——PC-PLUGIN-DESIGN §4.7；docs/plugin/DR2-OPT-DESIGN.md W10），
  /// 新文件直接入库（名称带 (dr2) 后缀；api=内置 drpy2 引擎哨兵 +
  /// ext=file://规则文件，由 drpy2 引擎装配）；被删文件对应条目
  /// 自动清理（2026-09-19 todo4#3）。
  Future<void> syncDr2LocalSources() async {
    try {
      final scanRoot = await Dr2SourceStore.localDir().catchError(
        (_) => Directory('dsplayer_local_unavailable'),
      );
      final scanned = await Dr2SourceStore.scanLocalSites();
      pruneMissingLocalSites(
        isLocalOf: (s) => Dr2SourceStore.isLocalKey(s.key),
        isKeyOf: Dr2SourceStore.isLocalKey,
        scannedKeys: scanned.map((s) => s.key).toSet(),
        tag: 'dr2_local',
        scanRoot: scanRoot,
      );
      if (scanned.isEmpty) return;
      debugPrint('[dr2_local] scanned ${scanned.length}');
      // 收录链×回收站互斥（R1-B，同 qjs 路）
      final trashed = await SiteTrash.trashedSafeKeys();
      for (final site in scanned) {
        if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
        final existing = sites.firstWhereOrNull((s) => s.key == site.key);
        if (existing == null) {
          addSite(site);
        } else if (existing.api != site.api || existing.name != site.name) {
          // 装配规则变了（同 key：文件名即 key）：刷新 api/name，保留用户 ext
          updateSite(
            T4Site(
              key: existing.key,
              name: site.name,
              api: site.api,
              ext: existing.ext,
              searchable: existing.searchable,
              quickSearch: existing.quickSearch,
              filterable: existing.filterable,
              mergeList: existing.mergeList,
              icon: existing.icon,
              category: existing.category,
              sourceType: existing.sourceType,
              moreActions: existing.moreActions,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('[dr2_local] sync failed: $e');
    }
  }

  /// 扫描本地 drpy3 源目录（spider/dr3/，Android sdcard / 桌面 appSupport
  /// 同构——PC-PLUGIN-DESIGN §4.7），新文件直接入库（名称=文件名
  /// 带 (DR3) 后缀，2026-09-19 todo4#8 由 (D3) 统一）；drpy2 老源特征过滤
  /// （fjs 不支持，Drpy3SourceStore）；文件变化按内容刷新装载（首次调用时
  /// 重读文件 loadSource）；删除文件对应条目自动清理（2026-09-19 todo4#3）。
  Future<void> syncDrpy3LocalSources() async {
    try {
      final scanRoot = await Drpy3SourceStore.localDir().catchError(
        (_) => Directory('dsplayer_local_unavailable'),
      );
      final scanned = await Drpy3SourceStore.scanLocalSites();
      pruneMissingLocalSites(
        isLocalOf: (s) => Drpy3SourceStore.isLocalKey(s.key),
        isKeyOf: Drpy3SourceStore.isLocalKey,
        scannedKeys: scanned.map((s) => s.key).toSet(),
        tag: 'drpy3_local',
        scanRoot: scanRoot,
      );
      if (scanned.isEmpty) return;
      debugPrint('[drpy3_local] scanned ${scanned.length}');
      // 源热更（2026-09-28）：sync 即「磁盘真相可能已变」——无条件失效
      // 引擎内装载缓存，下次调用重读文件 loadSource（同 key 替换实例 =
      // 热更路径）。此前 Drpy3SpiderClient.invalidate 零调用，本地源文件
      // 修改（含 agent write_source）必须重启 app 才生效
      for (final site in scanned) {
        unawaited(Drpy3SpiderClient.invalidate(site.key));
      }
      // 收录链×回收站互斥（R1-B，同 qjs 路）
      final trashed = await SiteTrash.trashedSafeKeys();
      for (final site in scanned) {
        if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
        final existing = sites.firstWhereOrNull((s) => s.key == site.key);
        if (existing == null) {
          addSite(site);
        } else if (existing.api != site.api || existing.name != site.name) {
          updateSite(
            T4Site(
              key: existing.key,
              name: site.name,
              api: site.api,
              ext: existing.ext,
              searchable: existing.searchable,
              quickSearch: existing.quickSearch,
              filterable: existing.filterable,
              mergeList: existing.mergeList,
              icon: existing.icon,
              category: existing.category,
              sourceType: existing.sourceType,
              moreActions: existing.moreActions,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('[drpy3_local] sync failed: $e');
    }
  }

  /// 扫描本地 Web 源目录（spider/html/，Android sdcard / 桌面 appSupport
  /// 同构——docs/web/WEB-SOURCE-DESIGN.md §3.2）：单 html 文件与含
  /// index.html 的目录包各注册一源（名称带 (WEB) 后缀）；文件删除对应
  /// 条目自动清理（pruneMissingLocalSites 软删回收站语义，同四路本地源）。
  Future<void> syncWebLocalSources() async {
    try {
      // 授权通过即建目录（py 同款）：app 身份 mkdir 规避 adb/root 预建
      // 目录在部分 FUSE（雷电 Android 9 实锤）对 app 呈现 other 无 r 位
      // → listSync errno 13 的扫描失败
      await WebSourceStore.ensureLocalDir();
      final scanRoot = await WebSourceStore.localDir().catchError(
        (_) => Directory('dsplayer_local_unavailable'),
      );
      final scanned = await WebSourceStore.scanLocalSites();
      pruneMissingLocalSites(
        isLocalOf: (s) => WebSourceStore.isLocalKey(s.key),
        isKeyOf: WebSourceStore.isLocalKey,
        scannedKeys: scanned.map((s) => s.key).toSet(),
        tag: 'web_local',
        scanRoot: scanRoot,
      );
      if (scanned.isEmpty) return;
      debugPrint('[web_local] scanned ${scanned.length}');
      // 收录链×回收站互斥（R1-B，同 qjs 路）
      final trashed = await SiteTrash.trashedSafeKeys();
      for (final site in scanned) {
        if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
        final existing = sites.firstWhereOrNull((s) => s.key == site.key);
        if (existing == null) {
          addSite(site);
        } else if (existing.api != site.api || existing.name != site.name) {
          updateSite(
            T4Site(
              key: existing.key,
              name: site.name,
              api: site.api,
              ext: existing.ext,
              searchable: existing.searchable,
              quickSearch: existing.quickSearch,
              filterable: existing.filterable,
              mergeList: existing.mergeList,
              icon: existing.icon,
              category: existing.category,
              sourceType: existing.sourceType,
              moreActions: existing.moreActions,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('[web_local] sync failed: $e');
    }
  }

  /// 扫描 sdcard 本地源目录，未入库文件以文件头 @header 元数据入库。
  /// 已入库条目以**文件内容 sha** 判定是否刷新：文件变化（或从未应用过头
  /// 元数据的存量）→ 重读头声明覆盖 name/三开关/类型/图标（ext 保留用户值）；
  /// 文件未变 → 完全不动（用户在管理页的批量设置/编辑得以保留）。
  /// sdcard 上被删文件对应条目自动清理（2026-09-19 todo4#3，授权通过才判定，
  /// 无权限时文件系统不可读不动条目）。
  /// PC 已随 python-win worker 放开（PC-PY-EXEC-DESIGN §5.5-2）：本地目录
  /// 走 `<appSupport>/sdcard/dsplayer/spider/hipy` 桌面模拟根，.so 形态由
  /// scanLocalSources 平台跳过（架构不兼容永不可执行）。
  /// 进行中的 py 同步（并发合并：页面刷新/启动扫描/调试钩子同时触发只跑一次）
  Future<void>? _pySyncInflight;
  static DateTime? _pyLastSyncAt;

  /// 15s 内的重复扫描直接复用（启动扫描刚跑过时打开管理页不再重扫）。
  /// 手动刷新/导入/外部文件变化后必须传 force=true。
  Future<void> syncPyLocalSources({bool force = false, bool? storageGranted}) {
    final existing = _pySyncInflight;
    if (existing != null) return existing;
    final last = _pyLastSyncAt;
    if (!force &&
        last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 15)) {
      return Future<void>.value();
    }
    return _pySyncInflight =
        _doSyncPyLocalSources(storageGranted: storageGranted).whenComplete(() {
      _pySyncInflight = null;
    });
  }

  Future<void> _doSyncPyLocalSources({bool? storageGranted}) async {
    // 打开 py 源管理页的耗时归因锚点（[py_local] sync done ...）：
    // scan=后台 isolate 扫描/哈希，total=含主线程落库的真实墙钟
    final sw = Stopwatch()..start();
    var scanMs = 0;
    try {
      final granted =
          storageGranted ?? await PyPluginManager.hasStoragePermission();
      debugPrint('[py_local] storage granted=$granted');
      if (!granted) return;
      // 授权通过即建目录：用户马上可以把 py 文件放进 sdcard
      PySourceStore.ensureLocalDir();
      // 扫描 + 读取 + sha256 + 文件头解析全在后台 isolate：73 个源约 3MB，
      // 主 isolate 逐文件 readAsBytesSync+sha256 是打开管理页卡顿的主源
      final t0 = sw.elapsedMilliseconds;
      final scanned = await PySourceStore.scanLocalSourcesParsed();
      scanMs = sw.elapsedMilliseconds - t0;
      debugPrint('[py_local] scanned ${scanned.length} in ${scanMs}ms');
      // key 规则 = local_py_<文件名去源后缀>（siteFromLocalFile 同款）
      String keyOf(PyScannedSource s) => '${PySourceStore.localKeyPrefix}${s.stem}';

      PySourceStore.setResolvedPaths({
        for (final s in scanned) keyOf(s): s.path,
      });

      // 批量落盘窗口：addSite/updateSite/prune 逐条触发的三份快照全链
      //（site box + setting 快照 + JSON 备份）合并成窗口关闭后的一次。
      // 首装 73 个本地源时这是打开管理页卡顿的第二个主源。
      await suspendPersistDuring(() async {
        pruneMissingLocalSites(
          isLocalOf: (s) => s.key.startsWith(PySourceStore.localKeyPrefix),
          isKeyOf: (k) => k.startsWith(PySourceStore.localKeyPrefix),
          scannedKeys: scanned.map(keyOf).toSet(),
          tag: 'py_local',
          scanRoot: Directory(PySourceStore.localDirPath),
        );
        // 收录链×回收站互斥（R1-B，同四路本地源）
        final trashed = await SiteTrash.trashedSafeKeys();
        final appliedShas = PySourceStore.appliedShaSnapshot();
        final toMark = <String, String>{};
        for (final s in scanned) {
          final site = T4Site.fromDbMap(s.site);
          if (trashed.contains(siteCheckSafeKeyOf(site.key))) continue;
          final existing = sites.firstWhereOrNull((e) => e.key == site.key);
          final applied = appliedShas[site.key];
          // 名称规则迁移：旧实现曾用 @header.title 命名本地源（丢文件名的
          // [书] 等成分，七猫实锤）——迁移为文件名规则命名
          final titleLegacy = s.headerTitle.isNotEmpty &&
              existing != null &&
              existing.name ==
                  '${s.headerTitle}${PySourceStore.displayNameSuffix}';
          if (existing == null) {
            addSite(site);
            toMark[site.key] = s.sha;
          } else if (applied == s.sha && !titleLegacy) {
            // 文件未变且名称符合现行规则：不动（管理页用户设置保留）
          } else {
            // 文件变化 / 从未应用 / title 旧规则名称迁移：按头+文件名刷新
            updateSite(
              T4Site(
                key: existing.key,
                name: site.name,
                api: existing.api,
                ext: existing.ext,
                searchable: site.searchable,
                quickSearch: site.quickSearch,
                filterable: site.filterable,
                icon: site.icon,
                category: site.category,
                fromProfile: existing.fromProfile,
                sourceType: existing.sourceType,
              ),
            );
            toMark[site.key] = s.sha;
          }
        }
        // 批量落库（N 次 Hive 写 → 1 次）
        PySourceStore.markAppliedShas(toMark);
      });
      _pyLastSyncAt = DateTime.now();
      debugPrint('[py_local] sync done: scan=${scanMs}ms '
          'total=${sw.elapsedMilliseconds}ms');
    } catch (e) {
      debugPrint('[py_local] sync failed: $e');
    }
  }

  // ============ 存取 ============

  String _profileSitesKey(String id) => 'profileSites:$id';

  List<T4Site> _loadProfileSites(String id) {
    final raw = GStorage.site.get(_profileSitesKey(id));
    if (raw is List) {
      return raw
          .map((e) => T4Site.fromDbMap(Map<String, dynamic>.from(e as Map)))
          .toList();
    }
    return [];
  }

  /// 回收站恢复接口源 → 回写活跃 profile 的持久层（R1-B 补链，2026-10-15
  /// 评审精修）：refreshProfile 的回收站过滤是覆盖式落盘，恢复后
  /// profileSites 缺此源；而 `_rebuildSites` 的快照播种只认手动/本地源
  /// 前缀——不回写则「恢复 + 离线重启」即丢（在线要等 1.5s 静默刷新拉回）。
  /// 手动/本地源不走 profile（各回各的收录链），无活跃 profile 不写。
  void appendProfileSiteOnRestore(T4Site s) {
    if (isManualOrLocalSite(s)) return;
    final id = activeProfileId.value;
    if (id.isEmpty || id == noneProfileId) return;
    final list = _loadProfileSites(id);
    if (list.any((e) => e.key == s.key)) return;
    _saveProfileSites(id, [...list, s]);
  }

  /// 持久化的合成站点快照（含手动源；fromProfile 为空的即手动源）
  List<T4Site> _loadPersistedSites() {
    final raw = GStorage.site.get('sites');
    if (raw is List) {
      return raw
          .map((e) => T4Site.fromDbMap(Map<String, dynamic>.from(e as Map)))
          .toList();
    }
    return const [];
  }

  void _saveProfileSites(String id, List<T4Site> list) {
    GStorage.site.put(
      _profileSitesKey(id),
      list.map((s) => s.toDbMap()).toList(),
    );
  }

  /// site box 整库快照 → setting box + 独立 JSON 文件（SiteBackup）。
  /// hive_ce 对写坏的自恢复 = 清空该 box，源配置会整箱丢失；
  /// 每次持久化后拍快照，启动时发现 site box 空了就还原。
  /// JSON 链（SiteBackup）额外覆盖电视地址等非 sites 键，且写法原子不惧崩溃。
  void _backupSiteConfig() {
    GStorage.setting.put(SettingBoxKey.siteBackup, GStorage.site.toMap());
    SiteBackup.save();
  }

  void _restoreFromBackupIfNeeded() {
    if (GStorage.site.isNotEmpty) return;
    // 链一：独立 JSON（原子写，覆盖全键，优先）
    final jsonBackup = SiteBackup.load();
    if (jsonBackup != null) {
      GStorage.site.putAll(jsonBackup.site);
      final live = GStorage.setting.get(SettingBoxKey.customLiveUrl);
      if ((live == null || live.toString().isEmpty) &&
          jsonBackup.customLiveUrl.isNotEmpty) {
        GStorage.setting.put(
          SettingBoxKey.customLiveUrl,
          jsonBackup.customLiveUrl,
        );
      }
      // ignore: avoid_print
      print('[site] site box 为空，已从 JSON 备份恢复 ${jsonBackup.site.length} 项配置');
      // 数据恢复路径必须留痕（设计 §3.5 site.restore：最该审计的地方曾是裸 print）
      Audit.log(
        'site.restore',
        after: {'count': '${jsonBackup.site.length}', 'from': 'json'},
      );
      return;
    }
    // 链二：setting-box 快照（历史遗留链，保留兜底）
    final snap = GStorage.setting.get(SettingBoxKey.siteBackup);
    if (snap is! Map || snap.isEmpty) return;
    GStorage.site.putAll(Map<String, dynamic>.from(snap));
    // ignore: avoid_print
    print('[site] site box 为空，已从备份恢复 ${snap.length} 项配置');
    Audit.log(
      'site.restore',
      after: {'count': '${snap.length}', 'from': 'snapshot'},
    );
  }

  /// 备份恢复后的重载入口（BACKUP-RESTORE §5.5 分发重载）：
  /// 全量重建 profiles/sites（恢复覆盖 site box 后 UI 同步）
  void reloadFromBox() => _loadFromDb();

  void _loadFromDb() {
    // profiles
    final rawProfiles = GStorage.site.get('profiles');
    if (rawProfiles is List) {
      profiles.value = rawProfiles
          .map(
            (e) => SourceProfile.fromMap(Map<String, dynamic>.from(e as Map)),
          )
          .toList();
    }
    activeProfileId.value =
        GStorage.site.get('activeProfileId')?.toString() ?? '';

    // 旧 configUrls 非空 → 迁移为 profiles（异步，不阻塞 UI）
    final urls = GStorage.site.get('configUrls');
    if (urls is List) {
      configUrls.value = urls.whereType<String>().toList();
    }
    if (configUrls.isNotEmpty && profiles.isEmpty) {
      _migrateConfigUrls();
    }

    _cleanupOrphanOnlineSites();
    _rebuildSites();
  }

  /// 孤儿在线源一次性清理（2026-09-17 源叠加治理存量面）：持久化合成快照
  /// 里的接口配置源（非手动/本地）视为旧接口残留，启动清除一次。播种过滤
  /// 已在 _rebuildSites 堵住增量，这里只清存量快照，防止「我的」页/选源
  /// 计数虚高。dr2local 等本地源由 isManualOrLocalSite 白名单保留。
  void _cleanupOrphanOnlineSites() {
    final flag = GStorage.setting.get(
      SettingBoxKey.orphanSitesCleaned,
      defaultValue: false,
    );
    if (flag == true) return;
    final persisted = _loadPersistedSites();
    final kept = persisted.where(isManualOrLocalSite).toList();
    final removed = persisted.length - kept.length;
    GStorage.site.put('sites', kept.map((s) => s.toDbMap()).toList());
    GStorage.setting.put(SettingBoxKey.orphanSitesCleaned, true);
    if (removed > 0) {
      debugPrint('[site] 孤儿在线源清理：移除 $removed 个旧接口残留');
      Audit.log('site.orphanCleanup', after: {'removed': '$removed'});
    }
    _backupSiteConfig();
  }

  void _persistProfiles() {
    GStorage.site.put(
      'profiles',
      profiles.map((p) => p.toMap()).toList(),
    );
    GStorage.site.put('activeProfileId', activeProfileId.value);
    _backupSiteConfig();
  }

  /// 手动/本地源判定（合成视图播种与孤儿清理共用，2026-09-17 源叠加治理）：
  /// manual_ 前缀=手动添加单源；*-local 类型或各类本地扫描 key 前缀=本地
  /// 自动源。接口配置源不满足任何一条——旧版把接口源直接并进合成视图且
  /// T4Site.fromProfile 恒空，播种过滤形同虚设，快照里的接口源切/删接口
  /// 都清不掉（用户实测的「源叠加」根因），一律不再按手动源播种。
  static bool isManualOrLocalSite(T4Site s) =>
      s.key.startsWith('manual_') ||
      s.key.startsWith('dr2local_') ||
      s.key.startsWith('local_js_') ||
      s.key.startsWith('local_py_') ||
      s.key.startsWith('local_drpy3_') ||
      s.key.startsWith('local_web_') ||
      s.sourceType.endsWith('-local');

  /// sites = active profile 站点 + 手动源（fromProfile 为空）
  void _rebuildSites() {
    final merged = <T4Site>[];
    final active = activeProfile;
    if (active != null) {
      // 自愈过滤：旧持久化数据里 type=3 全量收录期的 py-online 条目可能
      // api 为 .js（drpy2/catvod，非 py 脚本）——过滤防止误走 py 链路；
      // qjs-online 对称校验 api 必须含 .js
      merged.addAll(
        _loadProfileSites(active.id).where(
          (s) =>
              (s.sourceType != 'py-online' || s.api.contains('.py')) &&
              (s.sourceType != 'qjs-online' || s.api.contains('.js')),
        ),
      );
    }
    // 手动/本地源：运行中沿用内存（改动即时生效）；启动首帧内存为空，
    // 从持久化快照播种（否则手动源重启即丢）。只认 isManualOrLocalSite，
    // 快照里的接口配置源不再播种（见 isManualOrLocalSite 注释）
    final manualSource = sites.isNotEmpty ? sites : _loadPersistedSites();
    for (final s in manualSource) {
      if (isManualOrLocalSite(s) && !merged.any((m) => m.key == s.key)) {
        merged.add(s);
      }
    }
    sites.value = merged;
    // current 校正：跳过禁用源（回落集 = activeSites，§3.2）
    final curKey = GStorage.site.get(LocalCacheKey.lastSiteKey);
    current.value = sites.firstWhereOrNull(
      (s) => s.key == curKey && !isSiteDisabled(s.key),
    );
    current.value ??= sites.firstWhereOrNull((s) => !isSiteDisabled(s.key));
    current.value ??= sites.firstOrNull;
    // 首页源失效校正（profile 切换/源删除后 key 不存在 → 回退跟随点播）；
    // 禁用集并入判定（§3.2 回落集扩 activeSites）
    final hk = homeSiteKey.value;
    if (hk != null &&
        (!merged.any((s) => s.key == hk) || disabledKeys.contains(hk))) {
      homeSiteKey.value = null;
      GStorage.site.delete('homeSiteKey');
    }
    // 源配置解析器随 active profile 同步注入（docs/t4/PARSE-MANAGE-DESIGN.md §2.4；
    // 启动首帧 ParseManager 尚未注册，ParseManager.onInit 自行播种）
    if (Get.isRegistered<ParseManager>()) {
      ParseManager.to.applyProfileParses(active?.id ?? '');
    }
    _persistSites();
  }

  void _persistSites() {
    // 批量扫描窗口内只攒不写（PERF B2 余项 N→1）：首装几十个本地源时
    // addSite 逐条触发的落盘合并为窗口关闭后一次
    if (_persistSuspended > 0) return;
    // 脏检查短路（PERF B1-4）：无变更（启动 _rebuildSites 大多数情况）直接
    // 跳过三份快照全链（site box 写 + setting 快照 + JSON 备份 ≈0.2-1MB/次）
    final next = sites.map((s) => s.toDbMap()).toList();
    if (const DeepCollectionEquality().equals(
      next,
      GStorage.site.get('sites'),
    )) {
      return;
    }
    GStorage.site.put('sites', next);
    _backupSiteConfig();
  }

  int _persistSuspended = 0;

  /// 批量落盘窗口：挂起期间 [_persistSites] 短路，窗口关闭统一落盘一次
  ///（本地源四路扫描的 N 次增量落盘 → 1 次）。可嵌套（计数归零才落盘）。
  Future<T> suspendPersistDuring<T>(Future<T> Function() fn) async {
    _persistSuspended++;
    try {
      return await fn();
    } finally {
      // box 已关（测试 tearDown/关停竞态）时让位——后台扫描的收尾落盘
      // 不允许炸出 HiveError（storage_quarantine_test 实锤）
      if (--_persistSuspended == 0 && GStorage.site.isOpen) {
        _persistSites();
      }
    }
  }

  SourceProfile? get activeProfile =>
      profiles.firstWhereOrNull((p) => p.id == activeProfileId.value);

  /// profile 站点数（设置页副标题展示）
  int profileSiteCount(String id) => _loadProfileSites(id).length;

  /// 源分类计数（「我的」页统计卡，2026-09-17）：在线=合成视图中的接口
  /// 配置源（减法：总数-手动-本地，自动含 _rebuildSites 自愈过滤差异）；
  /// 手动=manual_ 前缀手动单源；本地=本地扫描源。三者之和 = sites.length
  ({int online, int manual, int local}) get siteCounts {
    final manual = sites.where((s) => s.key.startsWith('manual_')).length;
    final local = sites
        .where((s) => !s.key.startsWith('manual_') && isManualOrLocalSite(s))
        .length;
    return (
      online: sites.length - manual - local,
      manual: manual,
      local: local,
    );
  }

  /// 启动时旧 configUrls → profiles 迁移（第一个设为 active），
  /// 逐个请求解析，完成后清空 configUrls。失败静默保留 profile（可手动刷新）。
  Future<void> _migrateConfigUrls() async {
    final urls = List<String>.from(configUrls);
    for (var i = 0; i < urls.length; i++) {
      final url = urls[i];
      final p = _createProfile(url, enabled: i == 0);
      profiles.add(p);
      try {
        final data = configMapOf(await T4Request.get(url));
        if (data != null) {
          _storeLives(data);
          _storeParses(p.id, data);
          final result = _parseConfigInto(
            jsonEncode(data),
            p.url,
          );
          if (result != null) {
            _saveProfileSites(p.id, result);
          }
        }
      } catch (_) {
        // 迁移失败静默，profile 保留空站点集
      }
    }
    if (activeProfileId.value.isEmpty && profiles.isNotEmpty) {
      activeProfileId.value = profiles.first.id;
    }
    _persistProfiles();
    GStorage.site.put('configUrls', <String>[]);
    configUrls.clear();
    _rebuildSites();
  }

  // ============ profile 管理 ============

  SourceProfile _createProfile(String url, {bool enabled = false}) {
    // 取名：http 配置用 host；file:// 配置 host 恒空，取文件名（FILE-PROXY §C2，
    // 兜底仍用整串）
    String host = url;
    try {
      final uri = Uri.parse(url);
      if (uri.isScheme('FILE')) {
        final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
        if (segs.isNotEmpty) {
          final name = segs.last;
          final dot = name.lastIndexOf('.');
          host = dot > 0 ? name.substring(0, dot) : name;
        }
      } else {
        host = uri.host;
      }
    } catch (_) {}
    if (host.isEmpty) host = url;
    final id = _hash8(url);
    return SourceProfile(id: id, name: host, url: url, enabled: enabled);
  }

  static String _hash8(String s) {
    // FNV-1a 32bit 前 8 位十六进制（免 crypto 依赖的稳定短 id）
    var h = 0x811c9dc5;
    for (final code in s.codeUnits) {
      h ^= code;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  /// 导入配置 URL：创建 profile → 请求解析 → 写 profileSites → 重建 sites。
  /// 返回 null 表示请求/格式失败（profile 保留旧站点集）。
  Future<SourceProfile?> importConfigUrl(String url) async {
    if (url.isEmpty) return null;
    final existing = profiles.firstWhereOrNull((p) => p.url == url);
    final profile = existing ?? _createProfile(url);
    if (existing == null) {
      profiles.add(profile);
      _persistProfiles();
    }
    final ok = await refreshProfile(profile.id);
    return ok ? profiles.firstWhereOrNull((p) => p.id == profile.id) : null;
  }

  /// km fork 钩子：只登记 profile（不拉取），已存在则原样返回
  SourceProfile kmEnsureProfile(String url, String name) {
    final existing = profiles.firstWhereOrNull((p) => p.url == url);
    if (existing != null) return existing;
    final created = _createProfile(url).copyWith(name: name);
    profiles.add(created);
    _persistProfiles();
    return created;
  }

  /// 刷新 profile：重新 GET → 覆盖 profileSites → 若为 active 则重建。
  /// [timeout] 拉取超时（null = 不额外限时，走 dio 自身配置）
  Future<bool> refreshProfile(String id, {Duration? timeout}) async {
    final profile = profiles.firstWhereOrNull((p) => p.id == id);
    if (profile == null || profile.url.isEmpty) return false;
    try {
      // km fork：fetchConfig 多认 km-asset://；convert 展开 TVBox 多仓索引
      var respFuture = KmHooks.fetchConfig(profile.url);
      if (timeout != null) respFuture = respFuture.timeout(timeout);
      final raw = configMapOf(await respFuture);
      if (raw == null) {
        debugPrint('[DSDEBUG] refreshProfile: configMapOf null');
        return false;
      }
      final data = await KmHooks.convert(id, profile.url, raw);
      _storeLives(data);
      _storeParses(id, data);
      final list = _parseConfigMap(data, profile.url);
      if (list == null) {
        debugPrint('[DSDEBUG] refreshProfile: _parseConfigMap null');
        return false;
      }
      // 收录链×回收站互斥（R1-B）：接口源删除后不再随刷新回灌（恢复 =
      // 回收站出站，过滤自然放行）；过滤同时落 profileSites，防旧键复活
      final trashed = await SiteTrash.trashedSafeKeys();
      final kept = trashed.isEmpty
          ? list
          : list
              .where((s) => !trashed.contains(siteCheckSafeKeyOf(s.key)))
              .toList();
      _saveProfileSites(id, kept);
      final idx = profiles.indexWhere((p) => p.id == id);
      if (idx >= 0) {
        profiles[idx] = profiles[idx].copyWith(
          lastRefresh: DateTime.now().millisecondsSinceEpoch,
        );
        _persistProfiles();
      }
      if (id == activeProfileId.value) {
        _rebuildSites();
      }
      return true;
    } catch (e, s) {
      // 拉取失败诊断（七期盒子实锤：宽口径吞错导致「接口在但拉不到」
      // 无从定位——真实异常直出 logcat）
      debugPrint('[DSDEBUG] refreshProfile 拉取异常: $e\n${s.toString()}');
      return false;
    }
  }

  /// 启用 profile（radio 单选）：重建合成 sites；current 失效则取第一个。
  /// [noneProfileId] 表示「不使用接口」：全部 enabled 置 false，sites 只剩
  /// 手动/本地源（activeProfile getter 对哨兵自然返回 null，无需特判）。
  Future<void> activateProfile(String id) async {
    activeProfileId.value = id;
    for (var i = 0; i < profiles.length; i++) {
      profiles[i] = profiles[i].copyWith(enabled: profiles[i].id == id);
    }
    _persistProfiles();
    _rebuildSites();
    profiles.refresh();
  }

  /// 启动时后台静默刷新当前 profile（不阻塞 UI，失败静默）
  Future<void> silentRefreshActive() async {
    final id = activeProfileId.value;
    if (id.isEmpty) return;
    await refreshProfile(id);
  }

  /// 添加接口并立即激活（2026-09-17 需求）：创建/复用 profile → 切换启用 →
  /// 10s 超时拉取校验；宽口径失败（超时/网络错/解析 0 源）回退之前的接口。
  /// 失败接口保留（可手动重试/删除）。返回 null=成功；否则为 toast 文案。
  Future<String?> addAndActivateProfile(String url, {String? name}) async {
    if (url.isEmpty) return '地址为空';
    final prevActive = activeProfileId.value;
    final existing = profiles.firstWhereOrNull((p) => p.url == url);
    final profile = existing ?? _createProfile(url);
    if (existing == null) {
      profiles.add(profile);
      _persistProfiles();
    }
    final trimmed = name?.trim() ?? '';
    if (trimmed.isNotEmpty && trimmed != profile.name) {
      renameProfile(profile.id, trimmed);
    }
    await activateProfile(profile.id);
    final ok = await refreshProfile(
      profile.id,
      timeout: const Duration(seconds: 10),
    );
    if (!ok || profileSiteCount(profile.id) == 0) {
      await activateProfile(prevActive);
      return ok ? '接口未发现可用源，已回退' : '拉取失败（超时或网络错误），已回退';
    }
    return null;
  }

  /// 换源弹层手动刷新：重新拉取当前启用接口配置 + 重扫各类本地源
  /// （docs/ui/SITE-PICKER-UPGRADE-DESIGN.md §3.1）。
  /// 返回刷新前后的源数量差（新-旧）供 toast 文案；-1 表示接口刷新失败
  /// （本地源同步仍执行完成）。无启用 profile 视为成功（纯本地源场景）。
  Future<int> refreshActiveWithLocal() async {
    final before = sites.length;
    final id = activeProfileId.value;
    final ok = id.isEmpty ? true : await refreshProfile(id);
    await suspendPersistDuring(
      () => Future.wait([
        syncPyLocalSources(force: true),
        syncQjsLocalSources(),
        syncDr2LocalSources(),
        syncDrpy3LocalSources(),
        syncWebLocalSources(),
      ]),
    );
    if (!ok) return -1;
    return sites.length - before;
  }

  void renameProfile(String id, String name) {
    final idx = profiles.indexWhere((p) => p.id == id);
    if (idx >= 0) {
      profiles[idx] = profiles[idx].copyWith(name: name);
      _persistProfiles();
    }
  }

  /// 编辑接口 profile（名称+配置 URL 均可改，源管理「编辑」菜单）。
  /// URL 变化则重算 id（id=hash8(url)）、清理旧配置数据、迁移启用态并
  /// 重新拉取配置；仅改名走轻量路径。返回 null=成功，否则为错误提示。
  Future<String?> editProfile(String id, {String? name, String? url}) async {
    final idx = profiles.indexWhere((p) => p.id == id);
    if (idx < 0) return '接口不存在';
    final old = profiles[idx];
    final newName = (name ?? old.name).trim();
    final newUrl = (url ?? old.url).trim();
    if (newName.isEmpty) return '名称不能为空';
    if (newUrl.isEmpty) return '配置地址不能为空';
    if (newUrl == old.url) {
      if (newName != old.name) renameProfile(id, newName);
      return null;
    }
    // URL 变化：id 重算；同地址已存在则拒绝（importConfigUrl 的去重语义）
    final newId = _hash8(newUrl);
    if (profiles.any((p) => p.id == newId && p.id != id)) {
      return '已存在相同地址的接口';
    }
    final wasActive = activeProfileId.value == id;
    GStorage.site.delete(_profileSitesKey(old.id));
    // 源配置解析器与 profileSites 同生命周期（docs/t4/PARSE-MANAGE-DESIGN.md §2.2）
    GStorage.site.delete('profileParses:${old.id}');
    GStorage.site.delete('profileParsesDisabled:${old.id}');
    profiles[idx] = SourceProfile(
      id: newId,
      name: newName,
      url: newUrl,
      enabled: old.enabled,
    );
    if (wasActive) activeProfileId.value = newId;
    _persistProfiles();
    final ok = await refreshProfile(newId);
    if (!ok) {
      return '新地址拉取失败（名称与地址已保存，可再编辑或删除）';
    }
    if (wasActive) _rebuildSites();
    profiles.refresh();
    return null;
  }

  void removeProfile(String id) {
    profiles.removeWhere((p) => p.id == id);
    GStorage.site.delete(_profileSitesKey(id));
    GStorage.site.delete('profileParses:$id');
    GStorage.site.delete('profileParsesDisabled:$id');
    if (activeProfileId.value == id) {
      activeProfileId.value = profiles.firstOrNull?.id ?? '';
      if (activeProfileId.value.isNotEmpty) {
        for (var i = 0; i < profiles.length; i++) {
          profiles[i] = profiles[i].copyWith(
            enabled: profiles[i].id == activeProfileId.value,
          );
        }
      }
    }
    _persistProfiles();
    _rebuildSites();
  }

  /// 拖拽排序（顺序仅影响展示）
  void reorderProfiles(int oldIndex, int newIndex) {
    if (newIndex > oldIndex) newIndex--;
    final p = profiles.removeAt(oldIndex);
    profiles.insert(newIndex.clamp(0, profiles.length), p);
    _persistProfiles();
  }

  /// 拉取响应 → 配置 Map：dio 仅对「json content-type + 标准 JSON」解码成
  /// Map，JSON5 文本（单引号/注释）或 text/plain 的标准 JSON 都会原样返回
  /// 字符串——这里统一落 JsonUtils 容错解析兜底（失败返回 null）
  @visibleForTesting
  static Map<String, dynamic>? configMapOf(dynamic data) {
    if (data is Map) return Map<String, dynamic>.from(data);
    if (data is String) {
      final json = JsonUtils.parse(data);
      if (json is Map) return Map<String, dynamic>.from(json);
    }
    return null;
  }

  /// 解析配置 JSON 文本为站点列表（校验 sites 数组；type=4 T4 源 + type=3 中
  /// api 为 .py 的 hipy 源 / api 为 .js 的 TVBox 爬虫源自动进列表，
  /// docs/plugin/PY-PLUGIN-DESIGN.md §6.3、docs/plugin/QJS-PLUGIN-DESIGN.md §6.1）。
  /// [configUrl] = 配置文件下载地址：api/icon 相对路径（./ ../ 裸相对）以它为
  /// 基座归一成绝对（2026-09-19 todo4#15）。返回 null 表示格式错误。
  ///
  /// 离线单测直连（CMS 导入分流等，见 test/cms_client_test.dart）
  @visibleForTesting
  static List<T4Site>? parseConfigSitesForTest(
    String content,
    String configUrl,
  ) => _parseConfigInto(content, configUrl);

  static List<T4Site>? _parseConfigInto(String content, String configUrl) {
    final json = JsonUtils.parse(content);
    return json is Map ? _parseConfigMap(json, configUrl) : null;
  }

  /// file:// api 的 drpy3 内容嗅探（指南 §5.3 判别特征）：`defineSource(`
  /// 是 drpy3 API 独有（cat/dr2 源不会有）；dr2 特征（`var rule =`/
  /// `lang:'dr2'`）在先排除——漏判只是回落 qjs 与现状同，误判才是事故。
  /// 读失败/不存在一律 false（与 qjs 现状行为一致）。
  @visibleForTesting
  static bool sniffDrpy3File(String fileUrl) {
    try {
      final code = File(Uri.parse(fileUrl).toFilePath()).readAsStringSync();
      return code.contains('defineSource(') &&
          !code.contains('var rule =') &&
          !code.contains("lang:'dr2'") &&
          !code.contains('lang:"dr2"');
    } catch (_) {
      return false;
    }
  }

  /// Web 源 api 形态判定（docs/web/WEB-SOURCE-DESIGN.md §3.1 纯函数
  /// 单点维护）：`web://` 显式前缀（任意网页链接，含无后缀 API 站点），或
  /// `.html/.htm` 后缀（忽略大小写，覆盖在线 https?:// 与本地 file://）。
  /// 供 _parseConfigMap / addManualSite / web_source_store / 手动添加形态
  /// 感知复用。注意只看形态不看 type（type 维度由调用方判定）——与 isPy
  /// 判定同构。
  static bool isWebApi(String api) {
    final lower = api.toLowerCase();
    return lower.startsWith('web://') ||
        lower.endsWith('.html') ||
        lower.endsWith('.htm');
  }

  /// Web 源 api 归一化（手动添加/编辑/测活前置，2026-10-11「保证可用」）：
  /// - `web://http(s)://…` 原样（WebPane 剥前缀直载）
  /// - `web://file://…` 剥外层前缀 → `file://…`（否则 WebPane 对非 http
  ///   rest 会错拼 `https://file://`）
  /// - `file://…` 或 `/…` 裸本地路径的**目录形态**（无 .html/.htm 后缀）
  ///   自动补 `/index.html`（WebView 不能载目录，且无后缀 isWebApi 不
  ///   命中会落 t4 必挂）
  /// - 在线裸域名（`web://www.x.com` / `www.x.com`）原样（非目录语义）
  static String normalizeWebApi(String raw) {
    var api = raw.trim();
    if (api.isEmpty) return api;
    final lower = api.toLowerCase();
    if (lower.startsWith('web://')) {
      final rest = api.substring(6);
      if (rest.toLowerCase().startsWith('file://')) return rest;
      return api;
    }
    if (!lower.startsWith('http') &&
        !lower.endsWith('.html') &&
        !lower.endsWith('.htm') &&
        (lower.startsWith('file://') || api.startsWith('/'))) {
      return api.endsWith('/')
          ? '${api.substring(0, api.length - 1)}/index.html'
          : '$api/index.html';
    }
    return api;
  }

  /// T3 爬虫档 sourceType 解析（手动添加 t3 档，2026-10-11）：api 含 `.py`
  /// → py-online；含 `.js` → qjs-online（本地 js 统一 qjs-online，与
  /// _parseConfigInto 的在线/本地判定口径一致——本地差异由 api 形态表达）。
  /// 两者皆无 → null（表单提示「.py / .js 地址」）
  static String? t3SourceTypeOf(String api) {
    final lower = api.toLowerCase();
    if (lower.contains('.py')) return 'py-online';
    if (lower.contains('.js')) return 'qjs-online';
    return null;
  }

  /// Map 直入重载（PERF B1-4）：refreshProfile 已持有解析后的 Map，省掉
  /// jsonEncode → 再 parse 的全量往返（大配置 1-2MB ≈10-50ms 主 isolate）
  static List<T4Site>? _parseConfigMap(Map json, String configUrl) {
    if (json['sites'] is! List) return null;
    final list = <T4Site>[];
    for (final raw in json['sites'] as List) {
      if (raw is! Map) continue;
      final map = Map<String, dynamic>.from(raw);
      final typeStr = map['type']?.toString();
      final api = map['api']?.toString() ?? '';
      // type=3 混有多类源：api 含 .py 是本地可执行的 py 源；api 含 .js
      //（或 .js?，对齐 SpiderKind 判定）再分两族——**drpy3**（声明式源，由
      // QJS 引擎 bundle 跑，FILE-PROXY §C11）：快判 = `-dr3.js` 生态命名
      //（drpy-webpack 产物惯例）/ 路径含 `/dr3/` 段（对齐 sdcard spider/dr3
      // 目录语义），兜底 = file:// api 零成本读内容嗅探 `defineSource(`
      //（drpy3 API 独有，cat/dr2 源不会有；http 配置不嗅探，避免导入期
      // 批量下载脚本）；其余是 QuickJS 可执行的 TVBox 爬虫源
      //（cat 直连型/drpy2 引擎型）；type=0/1 是 CMS 资源站（t0 XML/t1 JSON，
      // docs/t4/CMS-ADAPTER-DESIGN.md）；其余（.jar 等）维持现状跳过
      final isPy = typeStr == '3' && api.contains('.py');
      final isJs =
          typeStr == '3' &&
          !isPy &&
          (api.contains('.js?') || api.endsWith('.js'));
      // Web 源（type=3 家族 html 分支，docs/web/WEB-SOURCE-DESIGN.md
      // §3.1）：py/js 先判（防 .html.py/.html.js 极端文件名误判），未命中的
      // type=3 再判 html 形态（web:// 前缀或 .html/.htm 后缀）
      final isWeb = typeStr == '3' && !isPy && !isJs && isWebApi(api);
      final isCms = typeStr == '0' || typeStr == '1';
      var isDr3 = false;
      if (isJs) {
        final na = normalizeRelativeUrl(api, [configUrl]);
        isDr3 = na.endsWith('-dr3.js') || na.contains('/dr3/');
        if (!isDr3 && na.startsWith('file://')) {
          isDr3 = sniffDrpy3File(na);
        }
      }
      // km fork：jar（csp_*）源走原生 DexClassLoader 宿主；jar 地址拼进 api（见 KmJarClient.apiOf）
      final jarApi = KmJarClient.supported
          ? KmJarClient.apiOf(map, spider: json['spider'], base: configUrl)
          : null;
      if (jarApi != null) {
        final site = T4Site.fromJson(map);
        if (site.key.isEmpty) continue;
        site.api = jarApi;
        site.sourceType = 'jar';
        if (site.category.isEmpty) site.category = '影视';
        list.add(site);
        continue;
      }
      if (!isPy && !isJs && !isCms && !isWeb && typeStr != '4') continue;
      final site = T4Site.fromJson(map);
      if (site.key.isEmpty || site.api.isEmpty) continue;
      // 相对 api/icon 以配置 URL 为基座归一（isPy/isJs 的判定已在上面对
      // 原始串做完，这里归一不影响分流）
      site.api = normalizeRelativeUrl(site.api, [configUrl]);
      if (site.icon.isNotEmpty) {
        site.icon = normalizeRelativeUrl(site.icon, [configUrl]);
      }
      // ext 保守归一（FILE-PROXY §C2）：只认显式 ./ ../ 前缀——ext 还可能是
      // JSON 串/对象/数字串（fromJson 已 jsonEncode），裸相对与业务文本
      // 区分度太低，宁漏归一（源侧报错可见）不误伤（改写业务文本）
      final rawExt = map['ext'];
      if (rawExt is String &&
          (rawExt.startsWith('./') || rawExt.startsWith('../'))) {
        site.ext = normalizeRelativeUrl(rawExt, [configUrl]);
      }
      if (isPy) {
        // py Web 源：元数据严格照抄条目，api 保留原始脚本 URL（供下载/更新缓存），
        // 由插件本地执行；接口刷新时条目自动跟随增减
        site.sourceType = 'py-online';
        if (site.category.isEmpty) site.category = '影视';
      } else if (isDr3) {
        // drpy3 Web 源（QJS 引擎）：api 保留归一后地址（file:// 由装载点
        // gatewayUrlOf 转代理拉取，http 原样）
        site.sourceType = 'drpy3-online';
        if (site.category.isEmpty) site.category = '影视';
      } else if (isJs) {
        // qjs Web 源：api 保留原始脚本 URL（worker 首调时同步下载+缓存依赖），
        // 由 QJS 插件引擎在宿主进程内执行
        site.sourceType = 'qjs-online';
        if (site.category.isEmpty) site.category = '影视';
      } else if (isCms) {
        // CMS 资源站（t0 XML / t1 JSON）：MacCMS 采集协议直连，CmsClient 适配
        site.sourceType = typeStr == '0' ? 'cms0' : 'cms1';
        if (site.category.isEmpty) site.category = '影视';
      } else if (isWeb) {
        // Web 源（html 分支）：api 即 HTML 页面地址原样保留（在线直载 /
        // file:// 经网关加载 / web:// 剥前缀），WebView 渲染 + ds 桥
        site.sourceType = 'web';
        if (site.category.isEmpty) site.category = '影视';
      }
      list.add(site);
    }
    return list;
  }

  // ============ 单源操作（合成视图层，原有 API 保留） ============

  void setCurrent(T4Site? site) {
    final old = current.value;
    if (old?.key != site?.key) {
      Audit.log(
        'site.switch',
        target: site?.name,
        before: {'key': old?.key},
        after: {'key': site?.key},
      );
    }
    current.value = site;
    if (site != null) {
      GStorage.site.put(LocalCacheKey.lastSiteKey, site.key);
    }
  }

  /// 首页源：未指定时跟随点播当前源（homeSiteKey 空）；指向禁用源时
  /// 视作未配置（§3.2 回落集 = activeSites，禁用解除不复活旧配置）
  T4Site? get homeSite {
    final k = homeSiteKey.value;
    if (k == null || k.isEmpty) return current.value;
    final s = byKey(k);
    return (s != null && !isSiteDisabled(k)) ? s : current.value;
  }

  /// 设置首页源（null/空 = 恢复跟随点播）
  void setHomeSiteKey(String? key) {
    homeSiteKey.value = (key == null || key.isEmpty) ? null : key;
    if (homeSiteKey.value == null) {
      GStorage.site.delete('homeSiteKey');
    } else {
      GStorage.site.put('homeSiteKey', homeSiteKey.value!);
    }
  }

  // ===== 自定义标签页源作用域（docs/ui/CUSTOM-NAV-TAB-DESIGN.md §三）=====
  // 特化 tab 的当前源独立于全局 current——「小说」tab 选源 A 不影响「点播」
  // tab，各 tab 各自记忆。照抄 homeSiteKey 范式泛化为按 tabId 的作用域表。

  /// tabId → 当前源（内存 Rx，供 ever 监听；懒建时恢复持久化记忆）
  final _scopedSites = <String, Rxn<T4Site>>{};

  static String _scopedStorageKey(String tabId) => 'lastSiteKey:tab:$tabId';

  /// tab 作用域 Rx（懒建 + 恢复持久化记忆；cfg 非空时无记忆懒初始化为
  /// 首个命中源）——特化 tab 消费方（VodController）ever 监听用。
  /// 命中集走 activeSites（禁用源不作为 tab 当前源，§五消费点 5）
  Rxn<T4Site> scopedRx(String tabId, {CustomTabConfig? cfg}) =>
      _scopedSites.putIfAbsent(tabId, () {
        final rx = Rxn<T4Site>();
        final k = GStorage.site.get(_scopedStorageKey(tabId))?.toString();
        if (k != null && k.isNotEmpty && !isSiteDisabled(k)) {
          rx.value = byKey(k);
        }
        if (rx.value == null && cfg != null) {
          final hit = matchSites(activeSites, cfg).firstOrNull;
          if (hit != null) {
            rx.value = hit;
            GStorage.site.put(_scopedStorageKey(tabId), hit.key);
          }
        }
        return rx;
      });

  /// 特化 tab 当前源：无记忆时懒初始化（cfg 非空才初始化——持久化记忆 →
  /// 过滤器首个命中源）；命中为空返回 null（页面走无可用源空态）
  T4Site? scopedSite(String tabId, {CustomTabConfig? cfg}) =>
      scopedRx(tabId, cfg: cfg).value;

  /// 写 + 持久化（tab 级换源入口）
  void setScopedSite(String tabId, T4Site site) {
    scopedRx(tabId).value = site;
    GStorage.site.put(_scopedStorageKey(tabId), site.key);
  }

  /// 作用域自愈（ShellController 在「源列表变化 / 配置保存启停」两时机驱动；
  /// 配置列表参数注入——本类不反向依赖配置持有方，红线 R2）：记忆源已删
  /// 或过滤器收窄后不再命中 → 回退首个命中源；配置已删的作用域整档清理
  /// （内存 Rx + 持久化 key，防 tag 泄漏同款纪律）
  void revalidateScopedSites(List<CustomTabConfig> configs) {
    for (final cfg in configs) {
      final rx = _scopedSites[cfg.id];
      if (rx == null) continue; // 无记忆无需自愈
      final cur = rx.value;
      // 记忆源已删/已禁用或过滤器收窄后不再命中 → 回退（§五消费点 5）
      if (cur != null &&
          byKey(cur.key) != null &&
          !isSiteDisabled(cur.key) &&
          matchCustomTab(cfg, cur)) {
        continue;
      }
      final hit = matchSites(activeSites, cfg).firstOrNull;
      rx.value = hit;
      if (hit != null) {
        GStorage.site.put(_scopedStorageKey(cfg.id), hit.key);
      } else {
        GStorage.site.delete(_scopedStorageKey(cfg.id));
      }
    }
    final liveIds = configs.map((c) => c.id).toSet();
    for (final id in _scopedSites.keys.toSet()) {
      if (!liveIds.contains(id)) {
        _scopedSites.remove(id)?.value = null;
        GStorage.site.delete(_scopedStorageKey(id));
      }
    }
  }

  void addSite(T4Site site) {
    sites.removeWhere((s) => s.key == site.key);
    sites.add(site);
    _persistSites();
  }

  void removeSite(String key) {
    sites.removeWhere((s) => s.key == key);
    if (current.value?.key == key) {
      setCurrent(sites.firstOrNull);
    }
    _persistSites();
  }

  /// 软删进回收站（SOURCE-CHECK-DESIGN §3.3，D8 全部删除统一软删）：
  /// 每源写 trash JSON（原子写）→ 从合成视图移除 → 合并落盘（自动进
  /// SiteBackup 快照链）。**本地源真源文件保留原位不移动**（恢复时校验）。
  /// trash JSON 写失败不硬删（防误伤优先，返回数不含它）。
  /// [from] = manual|profile|check（回收站来源标注与审计），
  /// [verdictOf] 可带检测结论（检测页批量删除时随行）。
  Future<int> trashSites(
    Iterable<String> keys, {
    String from = 'manual',
    String Function(String key)? verdictOf,
  }) async {
    var n = 0;
    final removedKeys = <String>[];
    await suspendPersistDuring(() async {
      for (final key in keys) {
        final s = byKey(key);
        if (s == null) continue;
        try {
          await SiteTrash.writeEntry(
            s,
            from: from,
            verdict: verdictOf?.call(key) ?? '',
          );
        } catch (e) {
          debugPrint('[site] trash write failed for $key: $e');
          continue;
        }
        removeSite(key);
        if (homeSiteKey.value == key) setHomeSiteKey(null);
        removedKeys.add(key);
        n++;
      }
    });
    // R6 disabledKeys 生命周期：删除即清禁用态——回灌/恢复后为干净启用态
    //（禁用集不随条目复活，防「复活但不可见」迷惑态）；单点落盘含快照
    if (removedKeys.any(disabledKeys.contains)) {
      disabledKeys
        ..removeAll(removedKeys)
        ..refresh();
      _persistDisabledKeys();
    }
    // 同款生命周期：Web 默认全屏标志也不随删源保留（恢复后为默认关）
    for (final k in removedKeys.where(webFullscreenKeys.contains).toList()) {
      setWebFullscreenDefault(k, false);
    }
    Audit.log('site.trash', after: {'count': '$n', 'from': from});
    return n;
  }

  void updateSite(T4Site site) {
    final idx = sites.indexWhere((s) => s.key == site.key);
    if (idx >= 0) {
      sites[idx] = site;
      _persistSites();
      if (current.value?.key == site.key) {
        setCurrent(site);
      }
    }
  }

  /// 当前源三元组（供详情/收藏/历史携带）
  SiteTuple? get currentTuple {
    final s = current.value;
    if (s == null) return null;
    return SiteTuple(
      key: s.key,
      api: s.api,
      ext: s.ext,
      sourceType: s.sourceType,
    );
  }

  SiteTuple tupleOf(T4Site s) =>
      SiteTuple(key: s.key, api: s.api, ext: s.ext, sourceType: s.sourceType);

  T4Site? byKey(String? key) =>
      key == null ? null : sites.firstWhereOrNull((s) => s.key == key);

  /// push_agent 站点（宽松匹配 endsWith，兼容 drpyS_push_agent，docs/t4/PUSH-PROTOCOL.md）
  T4Site? get pushAgent => sites.firstWhereOrNull(
    (s) => s.key == 'push_agent' || s.key.endsWith('push_agent'),
  );

  /// 配置 JSON 顺带取出 lives 存 box（docs/player/LIVE-DESIGN.md：不新增请求）
  static void _storeLives(dynamic json) {
    final lives = json['lives'];
    if (lives is List && lives.isNotEmpty) {
      GStorage.site.put('lives', lives);
    }
  }

  /// 配置 JSON 顺带取出 parses 存 site box（docs/t4/PARSE-MANAGE-DESIGN.md §2.2，
  /// 与 lives 同款不新增请求）；字段缺失/null 清旧键
  static void _storeParses(String profileId, dynamic json) {
    final parses = json is Map ? json['parses'] : null;
    ParseManager.storeProfileParses(
      profileId,
      parses is List ? parses : null,
    );
  }

  /// 手动导入 profile（id 固定，多次导入 upsert 同槽；url 空=非接口型）。
  /// 无可用接口 profile 时承接 importConfigJson 的源——有归属才能在切换
  /// 其他接口时正确换血，不再泄漏成无主源叠加（2026-09-17 治理）
  SourceProfile _ensureManualImportProfile() {
    final existing = profiles.firstWhereOrNull((p) => p.url.isEmpty);
    if (existing != null) return existing;
    final p = SourceProfile(id: 'manual_import', name: '手动导入', url: '');
    profiles.add(p);
    _persistProfiles();
    return p;
  }

  /// 从配置 JSON 文本导入（校验含 sites 数组，仅启用 type===4）。
  /// 有 active 接口 profile 时并入该 profile；否则并入手动导入 profile
  /// 并激活（源不进无主区，杜绝叠加）。
  ({int added, int updated}) importConfigJson(String content) {
    dynamic json;
    try {
      json = JsonUtils.parse(content);
    } catch (_) {}
    if (json is Map) _storeLives(json);
    final parsed = _parseConfigInto(content, '');
    if (parsed == null) {
      throw const FormatException('配置格式错误：缺少 sites 数组');
    }
    var added = 0;
    var updated = 0;
    final active = activeProfile;
    if (active != null && active.url.isNotEmpty) {
      // 并入 active profile 站点集
      final currentList = _loadProfileSites(active.id);
      for (final site in parsed) {
        final idx = currentList.indexWhere((s) => s.key == site.key);
        if (idx >= 0) {
          currentList[idx] = site;
          updated++;
        } else {
          currentList.add(site);
          added++;
        }
      }
      _saveProfileSites(active.id, currentList);
      _rebuildSites();
    } else {
      // 无可用接口 profile：并入手动导入 profile 并激活（有归属不叠加）
      final p = _ensureManualImportProfile();
      final list = _loadProfileSites(p.id);
      for (final site in parsed) {
        final idx = list.indexWhere((s) => s.key == site.key);
        if (idx >= 0) {
          list[idx] = site;
          updated++;
        } else {
          list.add(site);
          added++;
        }
      }
      _saveProfileSites(p.id, list);
      if (activeProfileId.value == p.id) {
        _rebuildSites();
      } else {
        activateProfile(p.id);
      }
    }
    return (added: added, updated: updated);
  }

  /// 手动添加单源（sourceType：'t4' 默认 / 'cms0' CMS-XML / 'cms1' CMS-JSON /
  /// 'web' Web 源）。三开关缺省对齐 T4Site（可搜 / 不可快搜 / 可筛选）；
  /// sourceType 未显式指定时 api 命中 Web 形态（web:// 前缀或 .html/.htm
  /// 后缀）自动按 'web' 入库，type 缺省按 3 处理（Web 源设计 §3.1）
  void addManualSite({
    required String name,
    required String api,
    String ext = '',
    String? sourceType,
    int searchable = 1,
    int quickSearch = 0,
    int filterable = 1,
  }) {
    final key = 'manual_${DateTime.now().millisecondsSinceEpoch}';
    addSite(
      T4Site(
        key: key,
        name: name,
        api: api,
        ext: ext,
        sourceType: sourceType ?? (isWebApi(api) ? 'web' : 't4'),
        searchable: searchable,
        quickSearch: quickSearch,
        filterable: filterable,
      ),
    );
    current.value ??= sites.lastOrNull;
  }

  /// 导出全部源为 JSON 字符串
  String exportSites() {
    return const JsonEncoder.withIndent('  ').convert({
      'sites': sites.map((s) => s.toDbMap()).toList(),
    });
  }

  void importSites(String content) => importConfigJson(content);

  void addConfigUrl(String url) {
    if (url.isEmpty || configUrls.contains(url)) return;
    configUrls.add(url);
    GStorage.site.put('configUrls', configUrls.toList());
  }

  void removeConfigUrl(String url) {
    configUrls.remove(url);
    GStorage.site.put('configUrls', configUrls.toList());
  }
}
