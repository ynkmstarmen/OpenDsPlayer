import 'package:ds_player/utils/breakpoints.dart';
import 'package:ds_player/utils/wide_layout.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:ds_player/models/t4/t4.dart';
import 'package:ds_player/models/common/filter_display.dart';
import 'package:ds_player/common/density.dart';
import 'package:ds_player/pages/shared/category_chips_bar.dart';
import 'package:ds_player/pages/shared/category_swipe.dart';
import 'package:ds_player/pages/shared/file_browser_content.dart';
import 'package:ds_player/pages/shared/filter_bar.dart';
import 'package:ds_player/pages/shared/filter_panel.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';
import 'package:ds_player/pages/common/focus/ds_focusable.dart';
import 'package:ds_player/common/widgets/section_header.dart';
import 'package:ds_player/common/widgets/source_icon.dart';
import 'package:ds_player/common/widgets/states.dart';
import 'package:ds_player/common/t4_image.dart';
import 'package:ds_player/common/widgets/vod_card.dart';
import 'package:ds_player/common/widgets/paged_vod_scroll_view.dart';
import 'package:ds_player/pages/shared/site_picker_sheet.dart';
import 'package:ds_player/common/widgets/vod_grid.dart';
import 'package:ds_player/common/widgets/vod_card_layout_controller.dart';
import 'package:ds_player/pages/shared/vod_layout_sheet.dart';
import 'package:ds_player/pages/home/home_controller.dart';
import 'package:ds_player/km/km_ui.dart'; // km fork
import 'package:ds_player/pages/web/web_pane.dart';
import 'package:ds_player/services/site/site_service.dart';
import 'package:ds_player/services/site/detail_source_queue.dart';
import 'package:ds_player/services/automation/ui_actions.dart';
import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/pages/home/home_browser_view.dart';
import 'package:ds_player/app/catalog.dart' show ProCatalog;
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/vod_name_text.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';

/// 首页（放映手册板块化，独立首页源）：推荐流（轮播/热播/推荐网格）
/// + 站内分类浏览（筛选面板/骨架屏/回顶，交互对齐点播页——切分类只刷网格区）
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final HomeController controller = Get.put(HomeController());
  List<T4Vod> _hotPool = const [];

  /// 文件浏览器式源共享态（docs/ui/FOLDER-UI-REDESIGN.md §4.2，与点播页
  /// 同款：排序会话级，视图持久化在 Pref）
  final FileBrowseState _browse = FileBrowseState();

  /// 推荐列表 → 热播池；worker 必须随 State 销毁（热重载/页面重建后
  /// 残留 worker 会对 disposed State setState 崩溃——实测坑）。
  /// ⚠ 必须在 initState 显式注册：late final 的初始化器在首次「读取」时
  /// 才执行，而 build 里没有引用——-ever 从未注册，轮播/热播从此不随
  /// list 填充出现（2026-09-12 首页轮播冷启动不显示的实锤根因）
  Worker? _listWorker;

  /// 网格首卡焦点节点（TV/横屏，与点播页同款 2026-09-25 拍板）：不传的话
  /// 壳层「进 tab 焦点落遍历序第一项」会把焦点投给筛选左栏首 chip——
  /// OK 误改筛选且到网格绕 10+ 键（2026-10-07 阅读助手源真机实锤）
  final FocusNode _firstCardFocus = FocusNode(debugLabel: 'homeFirstCard');

  @override
  void initState() {
    super.initState();
    // 筛选显示方式切换 → 整页重建（筛选行显隐 + 漏斗互斥同帧对齐）。
    // 常驻缓存页不随 Pref 变化重建，必须显式订阅（2026-10-16 真机实锤）
    filterDisplayNotifier.addListener(_onFilterDisplayChanged);
    // 首页源模式（浏览器/跟随点播/自定义）切换 → 整页重建（2026-10-20）。
    // 同上：常驻页不随 Pref 变化重建，漏订阅会「切了模式首页纹丝不动」。
    // 授权变更（激活/退授权）同样影响模式有效值，一并监听。
    ProCatalog.homeSourceModeRevision.addListener(_onHomeModeChanged);
    _listWorker = ever<List<T4Vod>>(controller.list, _onListChanged);
    // 真机自动化：首页语义入口（卡片/分类 chip/推荐）
    UiActions.bindScope('home', {
      'home.open_detail': () {
        final v = controller.list.firstOrNull;
        if (v != null) controller.openDetail(v);
      },
      'home.recommend': controller.backToRecommend,
      'home.filter': _openFilterPanel,
      // 方案 2 重置筛选（分类行重置钮；有已选时可见）
      'home.reset_filter': _resetFilters,
      'home.site': _pickHomeSite,
      for (var i = 0; i < 8; i++)
        'home.cat.$i': () {
          if (i < controller.classes.length) {
            controller.selectCategory(controller.classes[i]);
          }
        },
      // 左右滑切分类的语义入口（真机自动化禁坐标盲点，与手势同一条链）
      'home.swipe_next': () => _swipeCategory(true),
      'home.swipe_prev': () => _swipeCategory(false),
    });
  }

  @override
  void dispose() {
    UiActions.unbindOwner('home');
    UiActions.unbindOwner('home_filter');
    filterDisplayNotifier.removeListener(_onFilterDisplayChanged);
    ProCatalog.homeSourceModeRevision.removeListener(_onHomeModeChanged);
    _listWorker?.dispose();
    _firstCardFocus.dispose();
    super.dispose();
  }

  void _onFilterDisplayChanged() {
    if (mounted) setState(() {});
  }

  /// 首页源模式/授权变更：重建本页；若切回影视模式需重新拉数据
  void _onHomeModeChanged() {
    if (!mounted) return;
    setState(() {});
    // 从浏览器切回影视模式：控制器此前在浏览器态没拉过数据，补一次
    if (!controller.isBrowserMode) {
      controller.reload();
    }
  }

  /// 「正在热播」池：取推荐列表前 12（换一批时本地洗牌）
  void _onListChanged(List<T4Vod> l) {
    setState(() => _hotPool = l.take(12).toList());
  }

  void _shuffleHot() {
    setState(() => _hotPool = (_hotPool.toList()..shuffle(math.Random())));
  }

  @override
  Widget build(BuildContext context) {
    // 浏览器模式（2026-10-20）**必须在 Obx 之外分支**：浏览器视图一个 Rx
    // 都不读，包进 Obx 会触发 GetX「improper use」红屏（零依赖检测）。
    // 模式切换/授权变更由 initState 的 revision 监听 setState 驱动重建。
    if (controller.isBrowserMode) {
      // 背景色与影视模式同源（AppBackground.scaffoldColor 是运行时值，
      // 不能 const）；浏览器视图本身读 Pref 与地址栏状态，无需 Obx
      return Scaffold(
        backgroundColor: AppBackground.scaffoldColor,
        body: const SafeArea(bottom: false, child: HomeBrowserView()),
      );
    }
    return Scaffold(
      // 背景图启用时页底透明透出壳子背景层（AppBackground）
      backgroundColor: AppBackground.scaffoldColor,
      body: SafeArea(
        bottom: false,
        // km fork：顶部自检状态条
        child: Column(children: [
          const KmStatusBar(),
          Expanded(child:
        // 只读 error：错误时整页重试合理；loading 的响应域已下沉到网格
        // sliver 与进度条位（分类栏/轮播区不再随之重建闪烁，对齐点播页）
        child: Obx(() {
          final error = controller.error.value;
          if (error.isNotEmpty) {
            return ErrorRetry(error, onRetry: controller.reload);
          }
          // 同步段读值注册依赖（LayoutBuilder 的 builder 在布局阶段执行，
          // 在其中读 Rx 不注册——推荐流↔分类浏览的区块显隐会失效）
          final cat = controller.selectedCat.value;
          final hasFilters = controller.filters.isNotEmpty;
          // Web 源判定（Obx 同步段读 homeSite——LayoutBuilder 读 Rx
          // 不注册坑同上）：命中时内容区整体让位 WebPane（Web 源设计 §五）
          final homeSite = SiteController.to.homeSite;
          final webHome = homeSite?.isWeb ?? false;
          // 文件浏览器式源判定（与点播页同口径、同构位置——Obx 内每帧算）：
          // 文件源 home() 推荐列表恒空，推荐态判定全靠站点级记忆（RxSet，
          // 点播页/本页任一处出过 folder 即成立，跨会话持久化）
          final siteKey = homeSite?.key ?? '';
          if (siteKey.isNotEmpty) {
            FileBrowserSites.markIfAny(siteKey, controller.list);
          }
          final browser = siteKey.isNotEmpty &&
              (FileBrowserSites.contains(siteKey) ||
                  controller.list.any((v) => v.isFolder));
          return LayoutBuilder(builder: (context, constraints) {
            final isDesktop = constraints.maxWidth >= Bp.desktop;
            // 横屏与桌面宽屏同样常驻筛选左栏（对齐点播页，批次 2 拍板：
            // 遥控器在弹层里选 chip 效率低）
            final showSidebar =
                (isDesktop || isLandscapeUiForm) && cat != null && hasFilters;
            final content = webHome
                ? WebPane(
                    // siteKey 键控：切源自动销毁重建（实例策略 §5.1）
                    key: ValueKey(homeSite!.key),
                    site: homeSite,
                    scope: 'home',
                    hostNavId: 'nav.home',
                  )
                : _content(context, constraints, cat == null, browser);
            if (!showSidebar) return content;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: isLandscapeUiForm ? 168 : 220,
                  child: FilterPanel(
                    groups: controller.filters,
                    selection: controller.filterSelection,
                    onSelect: controller.setFilter,
                    onReset: controller.resetFilters,
                    isSidebar: true,
                  ),
                ),
                const VerticalDivider(width: 1, thickness: 1),
                Expanded(child: content),
              ],
            );
          });
        })),
        ]),
      ),
    );
  }

  /// 首页源入口（todo4#2，推荐行/分类行共用防漂移）：源名区可点唤起首页
  /// 换源弹窗（与点播页换源同款组件，只定首页源不动点播当前源）。
  /// Obx 必须在这里（读 homeSite 注册依赖）——调用处外层 Obx 已去掉，
  /// 否则外层零依赖抛异常拖垮整个首页 build（2026-09-20 实锤回归）
  Widget _homeSiteEntry(BuildContext context) {
    return Obx(() {
      final cs = Theme.of(context).colorScheme;
      final site = SiteController.to.homeSite;
      // DsFocusBox：GestureDetector 无任何焦点视觉，TV 补焦点色描边+OK 激活
      return DsFocusBox(
        onActivate: _pickHomeSite,
        borderRadius: 6,
        child: GestureDetector(
          onTap: _pickHomeSite,
          behavior: HitTestBehavior.opaque,
          // 纵向撑到与相邻布局按钮同高（30），扩大点区不改头部行高
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (site == null)
                  Text('未配置源',
                      style: TextStyle(fontSize: 12, color: cs.primary))
                else ...[
                  SourceIcon(site, size: 18, radius: 5),
                  const SizedBox(width: 5),
                  Text(site.name,
                      style: TextStyle(fontSize: 12, color: cs.primary)),
                  // 与点播页源名同款 ▾（keyboard_arrow_down）：两处点开的
                  // 都是同一个 showSitePicker 底部弹层，▸ 会被读成「跳转新页面」
                  Icon(Icons.keyboard_arrow_down, size: 18, color: cs.primary),
                ],
              ],
            ),
          ),
        ),
      );
    });
  }

  /// 横屏安全边距（原型 19 安全区：内容左右留 24dp）；竖屏维持 12
  double get _hPad => isLandscapeUiForm ? 24 : 12;

  /// 内容列：固定头（推荐模式 = 为你推荐行+轮播+分类 chips；分类模式 =
  /// 分类 chips，均透明透出背景层）+ 独立滚动区（热播/网格/加载更多）。
  /// 头部在滚动视口之外：轮播/分类常驻不穿透，且可完全透明透出背景
  Widget _content(
    BuildContext context,
    BoxConstraints constraints,
    bool recommending,
    bool browser,
  ) {
    return Column(
      children: [
        // ▎为你推荐行 + 轮播——仅推荐流模式；浏览器式源整段隐藏（拍板：
        // 文件源不需要推荐，海报流装饰不成立；轮播有 vodPic 过滤自然不出现）
        if (recommending && !browser) ...[
          Padding(
            padding: EdgeInsets.fromLTRB(_hPad, 8, _hPad, 0),
            child: const SectionHeader(title: '为你推荐'),
          ),
          // 轮播独立 Obx 订阅 list（2026-09-12）：此处处于 LayoutBuilder
          // builder 链，直接读 list 不注册依赖——冷启动 list 填充后轮播
          // 区不会重建，表现为「有分类有网格但轮播不出现」
          Obx(() {
            final banners = controller.list
                .where((e) => e.vodPic.isNotEmpty)
                .take(6)
                .toList();
            if (banners.isEmpty) return const SizedBox.shrink();
            return _Banner(list: banners, onTap: controller.openDetail);
          }),
        ],
        // ▎分类（chips 首项「推荐」回推荐流；选中分类就地刷新网格）
        Padding(
          padding: EdgeInsets.fromLTRB(_hPad, 0, _hPad, 0),
          // 布局切换 + 首页源入口整组恒驻此处（todo4#2）：推荐为空自动跳
          // 分类后推荐行消失也不影响换源；不包 Obx——入口组件自含
          //（2026-09-20 零依赖回归修复）
          child: SectionHeader(
            title: '分类',
            trailingWidget: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 卡片布局切换（与点播页同款面板）
                DsFocusBox(
                  onActivate: _pickCardLayout,
                  borderRadius: 6,
                  child: IconButton(
                    tooltip: '布局',
                    iconSize: 18,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.grid_view_outlined),
                    color: Theme.of(context).colorScheme.primary,
                    onPressed: _pickCardLayout,
                  ),
                ),
                const SizedBox(width: 4),
                _homeSiteEntry(context),
              ],
            ),
          ),
        ),
        // 分类 chips：固定常驻（滚动只滚下方内容）；换源/首屏（分类未
        // 就绪）→ 骨架胶囊；选中分类且有筛选时内嵌漏斗（与点播一致）
        Obx(() {
          final cat = controller.selectedCat.value;
          final classes = controller.classes;
          final hasRec = !controller.recommendHidden.value;
          final skeleton = classes.isEmpty && controller.loading.value;
          final tabs = [
            if (hasRec) const T4Category(typeId: '', name: '推荐'),
            ...classes,
          ];
          final selectedIdx = controller.chipIndexOf(cat);
          return CategoryChipsBar(
            scope: 'home',
            tabs: tabs,
            selectedIndex: selectedIdx,
            skeleton: skeleton,
            // 横屏筛选列常驻左栏，漏斗（筛选入口）同点播页仅在竖屏显示；
            // 两方案共用漏斗：方案 1 = 弹层入口，方案 2 = 显示⇄隐藏指示
            funnel: controller.filters.isNotEmpty && !isLandscapeUiForm,
            // 重置筛选入口（方案 2，展开钮前；仅竖屏且有已选时出现）
            preExpand:
                (filterDisplayNotifier.value == FilterDisplay.inline &&
                        !isLandscapeUiForm &&
                        controller.filterSelection.isNotEmpty)
                    ? _resetFilterBtn()
                    : null,
            onSelect: _onChipTap,
            onExpand: skeleton ? null : _showCategorySheet,
          );
        }),
        // 常驻筛选行块（方案 2）：分类行正下方「每组一行」
        _filterBar(constraints),
        // 切换中细进度条：贴分类栏下方，仅切分类/筛选/刷新期间显示
        Obx(() {
          final switching = controller.loading.value;
          return SizedBox(
            height: 2,
            child: switching ? const LinearProgressIndicator(minHeight: 2) : null,
          );
        }),
        // 滚动区：热播横滑行 + 网格 + 加载更多（头部的轮播/分类不随之滚动）
        Expanded(
          // 左右滑切分类（2026-10-18 用户需求）：分类栏在顶部，手腕懒得抬，
          // 内容区中下部补一条拇指横滑通道——手指左滑 = 下一个分类
          child: CategorySwipeDetector(
            onSwipe: _swipeCategory,
            // 文件浏览器式源（docs/ui/FOLDER-UI-REDESIGN.md，与点播页同构）：
            // 路径层+工具层+文件行形态；海报源零回归走原路径。
            // actionIdSuffix '.home'：FileBrowserScaffold 的 owner 固定
            // 'folder'+后缀，首页/点播同为常驻 tab（id 冲突先注册者优先），
            // 后缀隔离两条自动化域
            child: !browser
                ? _pagedBody(recommending, browser)
                : FileBrowserScaffold(
                    state: _browse,
                    crumbs: [FileCrumb(_browserCrumbName)],
                    statsText: _browserStats,
                    actionIdSuffix: '.home',
                    child: _pagedBody(recommending, browser),
                  ),
          ),
        ),
      ],
    );
  }

  /// 分页滚动区（browserMode 随 browser 换文件行/海报卡，参数与点播页同款；
  /// 正在热播横滑行仅推荐流海报形态展示，浏览器式源下隐藏）
  Widget _pagedBody(bool recommending, bool browser) {
    return PagedVodScrollView(
      controller: controller,
      onTap: controller.openDetail,
      firstCardFocusNode: _firstCardFocus,
      loadingPlaceholder: LoadingAnim.resolved(),
      browserMode: browser,
      browseState: _browse,
      browserOnMenu: () => showBrowseSortViewSheet(context, _browse),
      emptyText: browser ? '此目录为空' : null,
      emptyIcon:
          browser ? Icons.folder_open_outlined : Icons.inbox_outlined,
      extraSlivers: (context) => [
        // ▎正在热播 [换一批 ↻]——仅推荐流模式
        if (recommending && !browser && _hotPool.length >= 4)
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(_hPad, 0, _hPad, 0),
              child: SectionHeader(
                title: '正在热播',
                trailingWidget: TextButton.icon(
                  style: const ButtonStyle(
                    visualDensity:
                        VisualDensity(horizontal: -3, vertical: -2),
                  ),
                  onPressed: _shuffleHot,
                  icon: const Icon(Icons.refresh, size: 16),
                  label:
                      const Text('换一批', style: TextStyle(fontSize: 13)),
                ),
              ),
            ),
          ),
        if (recommending && !browser && _hotPool.length >= 4)
          SliverToBoxAdapter(child: _hotRow(context)),
      ],
    );
  }

  /// 浏览器根层单段路径（当前分类名；推荐流无分类 = 「推荐」，与点播页
  /// _currentCrumb 同口径）
  String get _browserCrumbName =>
      controller.selectedCat.value?.name ?? '推荐';

  /// 统计文案（FileBrowserScaffold 在 Obx 内调用，读 RxList 即响应）
  String _browserStats() {
    final items = controller.list.where(browserVisible).toList();
    final nFolder = items.where((v) => v.isFolder).length;
    return nFolder > 0
        ? '${items.length} 项 · $nFolder 个文件夹'
        : '${items.length} 项';
  }

  /// chips 点击：0=推荐（隐藏时无此项）；已选分类再点 → 方案 1 弹面板 /
  /// 方案 2 显示⇄隐藏常驻筛选块（漏斗图标为入口指示，用户拍板 2026-10-16）；
  /// 未选中分类正常切换
  void _onChipTap(int i) {
    if (!controller.recommendHidden.value && i == 0) {
      controller.backToRecommend();
      return;
    }
    final c = controller.classes[controller.classIndexFromChip(i)];
    final sel = controller.selectedCat.value;
    if (sel?.typeId == c.typeId) {
      if (controller.filters.isNotEmpty) {
        if (filterDisplayNotifier.value == FilterDisplay.inline) {
          filterCollapsedNotifier.value = !filterCollapsedNotifier.value;
        } else {
          _openFilterPanel();
        }
      }
      return;
    }
    controller.selectCategory(c);
  }

  /// 左右滑切分类（内容区手势，2026-10-18）：与手点 chip 走同一条
  /// 切换链（推荐 → 各分类 → …），到头不循环；滑完把选中 chip 滚进视野
  void _swipeCategory(bool next) {
    final hasRec = !controller.recommendHidden.value;
    final tabs = [
      if (hasRec) const T4Category(typeId: '', name: '推荐'),
      ...controller.classes,
    ];
    final target = categorySwipeTargetIndex(
      currentIndex: controller.chipIndexOf(controller.selectedCat.value),
      count: tabs.length,
      next: next,
    );
    if (target == null) return;
    if (hasRec && target == 0) {
      controller.backToRecommend();
    } else {
      controller.selectCategory(
        controller.classes[controller.classIndexFromChip(target)],
      );
    }
    // 下一帧再定位：chips 行随 selectedCat 重建，本帧目标 chip 可能还没
    // 布局出来（GlobalObjectKey 的 currentContext 为空则静默不滚动）
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => CategoryChipsBar.ensureChipVisible('home', target),
    );
  }

  /// 常驻筛选行块（方案 2，docs/ui/VOD-FILTER-MODE2-DESIGN.md §六）：
  /// 仅「竖屏/窄窗 + 用户在设置-外观选了常驻筛选行」时渲染。
  /// 注意 `_content` 在宽屏路径下也作为 Row 子项被构建，宽屏/横屏条件
  /// 必须在此自查（与 showSidebar 同一表达式，勿散写第二种口径）。
  /// 模式读 [filterDisplayNotifier]（页面已监听 it 整页重建）；⚠ FilterBar
  /// 自带 Obx——本方法勿用 Obx 包壳（零依赖红屏实锤）。
  Widget _filterBar(BoxConstraints constraints) {
    if (filterDisplayNotifier.value != FilterDisplay.inline) {
      return const SizedBox.shrink();
    }
    if (isLandscapeUiForm || constraints.maxWidth >= Bp.desktop) {
      return const SizedBox.shrink();
    }
    return FilterBar(
      groups: controller.filters,
      selection: controller.filterSelection,
      onSelect: controller.setFilter,
      actionsScope: 'home',
    );
  }

  /// 重置筛选（方案 2 分类行重置钮）：复用基座 resetFilters
  /// （清空 + toast + 回顶 + reload）；docs/ui/VOD-FILTER-MODE2-DESIGN.md §3.6
  void _resetFilters() => controller.resetFilters();

  /// 重置筛选钮（分类行 preExpand 槽；与「全部分类 ⌄」同尺寸同款）
  Widget _resetFilterBtn() {
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 2),
      child: DsFocusBox(
        onActivate: _resetFilters,
        child: IconButton(
          tooltip: '重置筛选',
          iconSize: Ds.ic2,
          color: AppColors.text2,
          constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
          padding: EdgeInsets.zero,
          icon: const Icon(Icons.restart_alt),
          onPressed: _resetFilters,
        ),
      ),
    );
  }

  /// 筛选面板（选中分类 chip 内嵌漏斗与桌面侧栏共用）。
  /// TV/横屏停用弹层：筛选列常驻左栏（与点播页同规则）；方案 2 下
  /// 本方法 = 确保常驻块显示（显示⇄隐藏切换在调用点由「点已选分类 chip」
  /// 承担；自动化 `home.filter` 亦由此获得落点）
  void _openFilterPanel() {
    // TV/横屏停用弹层：筛选列常驻左栏（与点播页同规则）
    if (isLandscapeUiForm) return;
    if (filterDisplayNotifier.value == FilterDisplay.inline) {
      filterCollapsedNotifier.value = false;
      return;
    }
    showFilterSheet(
      context,
      groups: controller.filters,
      selection: controller.filterSelection,
      onSelect: controller.setFilter,
      onReset: controller.resetFilters,
    );
  }

  /// 首页换源：与设置-源管理「首页源」同款弹窗（applyCurrent=false 只定
  /// 首页源，不动点播当前源）；HomeController 经 HomeSiteFeed 监听自动刷新
  Future<void> _pickHomeSite() async {
    final picked = await showSitePicker(
      context,
      applyCurrent: false,
      title: '选择首页源',
      // 「当前使用」标首页源而非点播源（2026-09-26 用户实锤串台）
      currentSiteKey: SiteController.to.homeSite?.key,
    );
    if (picked == null || !mounted) return;
    SiteController.to.setHomeSiteKey(picked.key);
    SmartDialog.showToast('首页源已切换为「${picked.name}」');
  }

  /// 全部分类底部面板：选完关面板并让 chips 行定位到选中项
  Future<void> _showCategorySheet() async {
    final classes = controller.classes;
    final sel = controller.selectedCat.value;
    final hasRec = !controller.recommendHidden.value;
    final tabs = [
      if (hasRec) const T4Category(typeId: '', name: '推荐'),
      ...classes,
    ];
    final current = controller.chipIndexOf(sel);
    final picked = await showCategorySheet(context, tabs: tabs, current: current);
    if (picked == null || !mounted) return;
    if (picked == 0 && hasRec) {
      await controller.backToRecommend();
    } else if (picked != current) {
      await controller.selectCategory(tabs[picked]);
    }
    CategoryChipsBar.ensureChipVisible('home', picked);
  }

  /// 卡片布局切换（与点播页共享面板，7 种布局）
  Future<void> _pickCardLayout() async {
    final picked = await showVodLayoutPicker<VodCardLayout>(
      context,
      current: vodCardLayout.layout.value,
    );
    if (picked == null || picked == vodCardLayout.layout.value) return;
    vodCardLayout.set(picked); // Rx 全局控制器：只重建依赖处，不再全 App 重建
    SmartDialog.showToast('已切换「${picked.label}」布局');
  }

  /// 「正在热播」横滑行：封面高度复算走 vod_grid 的比例常量
  /// （封面 = 宽/kPosterAspectRatio，文字区 kCardTextExtent），比例契约单点。
  /// TV 档卡宽 129（原型 6 卡均分）；焦点到底自动滚出下一屏由 SDK 遍历的
  /// Scrollable.ensureVisible 兜底，无需自写滚动
  Widget _hotRow(BuildContext context) {
    final tvForm = isLandscapeUiForm;
    final cardWidth = tvForm ? Ds.tvHotCardWidth : 124.0;
    return SizedBox(
      height: cardWidth / kPosterAspectRatio + kCardTextExtent,
      child: ListView.separated(
        padding: EdgeInsets.symmetric(horizontal: _hPad),
        scrollDirection: Axis.horizontal,
        itemCount: _hotPool.length,
        separatorBuilder: (_, _) =>
            SizedBox(width: tvForm ? 12 : 10),
        itemBuilder: (context, i) {
          final vod = _hotPool[i];
          return SizedBox(
            width: cardWidth,
            child: VodCard(
              vod: vod,
              // 点击登记所在列表（todo9#3 续播下一部：横滑 Feed 独立构造
              // 不经 VodGridSliver，需单独注册）
              onTap: () {
                DetailSourceQueue.register(_hotPool);
                controller.openDetail(vod);
              },
            ),
          );
        },
      ),
    );
  }
}

/// 轮播 Banner：自动 5s 轮播（交互重置计时），底部渐隐标题+remarks，圆点指示器
class _Banner extends StatefulWidget {
  const _Banner({required this.list, required this.onTap});

  final List<T4Vod> list;
  final ValueChanged<T4Vod> onTap;

  @override
  State<_Banner> createState() => _BannerState();
}

class _BannerState extends State<_Banner> {
  late final PageController _pageController;
  Timer? _timer;
  int _current = 0;

  @override
  void initState() {
    super.initState();
    // TV/横屏：全宽无缝轮播（原型 .banner 占满内容区）；竖屏维持 0.92 露边卡
    _pageController = PageController(
      viewportFraction: isLandscapeUiForm ? 1.0 : 0.92,
    );
    _restartTimer();
  }

  void _restartTimer() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted || widget.list.length < 2) return;
      final next = (_current + 1) % widget.list.length;
      _pageController.animateToPage(
        next,
        duration: const Duration(milliseconds: 400),
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _pageController.dispose();
    super.dispose();
  }

  void _page(int delta) {
    if (widget.list.length < 2) return;
    final next = (_current + delta) % widget.list.length;
    _pageController.animateToPage(
      next,
      duration: const Duration(milliseconds: 400),
      curve: Curves.easeOutCubic,
    );
    // onPageChanged 内已重置计时
  }

  @override
  Widget build(BuildContext context) {
    final tvForm = isLandscapeUiForm;
    // 矮视口适配（TV/手机横屏 540dp 高）：TV 恒 176（原型 .banner）封顶，
    // 更矮的手机横屏按视口 34% 收；竖屏维持 16:6 封 260 原公式
    final viewport = MediaQuery.sizeOf(context);
    final bannerHeight = tvForm
        ? math.min(Ds.tvBannerHeight, viewport.height * 0.34)
        : math.min(
            math.min(viewport.width * 6 / 16, 260.0),
            viewport.height * 0.32,
          );
    return Column(
      children: [
        SizedBox(height: bannerHeight, child: PageView.builder(
            controller: _pageController,
            itemCount: widget.list.length,
            onPageChanged: (i) {
              setState(() => _current = i);
              _restartTimer(); // 交互/翻页时重置计时
            },
            itemBuilder: (context, i) =>
                tvForm ? _tvBannerItem(i) : _mobileBannerItem(context, i),
          ),
        ),
        // TV 档轮播点叠图右上（原型 .bdots），不再占图下独立行
        if (!tvForm) ...[
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < widget.list.length; i++)
                AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  width: i == _current ? 14 : 5,
                  height: 5,
                  decoration: BoxDecoration(
                    color: i == _current
                        ? Theme.of(context).colorScheme.primary
                        : AppColors.border,
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  /// 竖屏轮播项（现状形态：0.92 露边 + 底部渐隐标题）
  Widget _mobileBannerItem(BuildContext context, int i) {
    final vod = widget.list[i];
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: i == 0 || i == widget.list.length - 1 ? 6 : 4,
      ),
      child: DsFocusable(
        onActivate: () => widget.onTap(vod),
        child: GestureDetector(
          onTap: () => widget.onTap(vod),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Stack(
              fit: StackFit.expand,
              children: [
                T4Image(vod.vodPic),
                Align(
                  alignment: Alignment.bottomLeft,
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(14, 28, 14, 10),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [Color(0xD9000000), Colors.transparent],
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          stripNameHtml(vod.vodName),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (vod.vodRemarks.isNotEmpty)
                          Text(
                            vod.vodRemarks,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.8),
                              fontSize: 11,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// TV 轮播项（原型 01 .banner）：全宽 176、左下 tag/大标题/元信息、
  /// 右上轮播点、右下「立即播放/详情」双按钮。图聚焦后 ←→ 翻页（原型
  /// 「获得焦点后才响应 ←→」——不拦截时 banner 左缘按 ← 会把焦点交回
  /// Rail），↑↓ 不拦照常移焦点
  Widget _tvBannerItem(int i) {
    final vod = widget.list[i];
    final edge = i == 0 || i == widget.list.length - 1;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: edge ? 12 : 0),
      child: DsFocusable(
        borderRadius: 12,
        onActivate: () => widget.onTap(vod),
        onDirection: (dir) {
          switch (dir) {
            case TraversalDirection.left:
              _page(-1);
            case TraversalDirection.right:
              _page(1);
            default:
              return false;
          }
          return true;
        },
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(
            fit: StackFit.expand,
            children: [
              T4Image(vod.vodPic),
              // 左→右渐隐遮罩（原型 .banner::before）
              const Positioned.fill(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.centerLeft,
                      end: Alignment.centerRight,
                      colors: [
                        Color(0x9E000000),
                        Color(0x2E000000),
                        Colors.transparent,
                      ],
                      stops: [0, 0.52, 1],
                    ),
                  ),
                ),
              ),
              // 左下文案（原型 .bcap）：tag + 27dp 标题 + 元信息
              Positioned(
                left: 24,
                right: 150,
                bottom: 20,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (vod.vodClass.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 9, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          vod.vodClass,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.only(top: 7),
                      child: Text(
                        stripNameHtml(vod.vodName),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 27,
                          height: 1.1,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.5,
                          color: Colors.white,
                          shadows: [
                            Shadow(
                              color: Color(0x66000000),
                              blurRadius: 10,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (vod.vodRemarks.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Text(
                          vod.vodRemarks,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: Colors.white.withValues(alpha: 0.88),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              // 右上轮播点（原型 .bdots：激活项拉长 18）
              Positioned(
                right: 22,
                top: 18,
                child: Row(
                  children: [
                    for (var i = 0; i < widget.list.length; i++)
                      Container(
                        width: i == _current ? 18 : 6,
                        height: 6,
                        margin: const EdgeInsets.only(left: 6),
                        decoration: BoxDecoration(
                          color: i == _current
                              ? Colors.white
                              : Colors.white.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                  ],
                ),
              ),
              // 右下双按钮（原型 .bbtns）
              Positioned(
                right: 22,
                bottom: 20,
                child: Row(
                  children: [
                    _tvBannerButton(
                      vod,
                      label: '立即播放',
                      icon: Icons.play_arrow_rounded,
                      solid: true,
                    ),
                    const SizedBox(width: 10),
                    _tvBannerButton(vod, label: '详情'),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// TV Banner 按钮（原型 .bbtns .tbtn）：solid=主色实底，否则白底墨字
  Widget _tvBannerButton(
    T4Vod vod, {
    required String label,
    IconData? icon,
    bool solid = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final fg = solid ? cs.onPrimary : AppColors.text1;
    return DsFocusable(
      borderRadius: 999,
      onActivate: () => widget.onTap(vod),
      child: GestureDetector(
        onTap: () => widget.onTap(vod),
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 42,
          padding: const EdgeInsets.symmetric(horizontal: 18),
          decoration: BoxDecoration(
            color: solid ? cs.primary : Colors.white.withValues(alpha: 0.92),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 17, color: fg),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
