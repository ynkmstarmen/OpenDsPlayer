import 'package:material_ui/material_ui.dart';
import 'package:get/get.dart';

import 'package:ds_player/km/km_modules.dart';
import 'package:ds_player/km/km_selfcheck.dart';
import 'package:ds_player/km/km_sources.dart';
import 'package:ds_player/pages/common/focus/ds_focus_box.dart';

/// 首页顶部自检状态条：触屏点按 / 遥控确定键都打开四卡面板
class KmStatusBar extends StatelessWidget {
  const KmStatusBar({super.key});

  @override
  Widget build(BuildContext context) {
    if (!Get.isRegistered<KmSelfCheck>()) return const SizedBox.shrink();
    final svc = KmSelfCheck.to;
    return Obx(() {
      final p = svc.phase.value;
      if (p.isEmpty) return const SizedBox.shrink();
      final d = svc.detail.value;
      final text = [svc.listInfo.value, p, d].where((e) => e.isNotEmpty).join(' · ');
      final cs = Theme.of(context).colorScheme;
      return DsFocusBox(
        onActivate: () => showKmCardsSheet(context),
        child: InkWell(
          onTap: () => showKmCardsSheet(context),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Row(
              children: [
                if (svc.running.value)
                  const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.5))
                else
                  Icon(Icons.verified_outlined, size: 14, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ),
                Icon(Icons.chevron_right, size: 14, color: cs.onSurfaceVariant),
              ],
            ),
          ),
        ),
      );
    });
  }
}

/// 设置 → 源管理顶部入口
class KmSettingsTile extends StatelessWidget {
  const KmSettingsTile({super.key});

  @override
  Widget build(BuildContext context) {
    if (!Get.isRegistered<KmSelfCheck>()) return const SizedBox.shrink();
    final svc = KmSelfCheck.to;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Obx(() {
        final card = svc.activeCard.value;
        final jar = card == null ? 0 : svc.jarSkipped(card);
        return ListTile(
          dense: true,
          leading: const Icon(Icons.layers_outlined, size: 20),
          title: Text('km 四卡源：${card?.label ?? '未启用'}', style: const TextStyle(fontSize: 13)),
          subtitle: Text('已跳过 $jar 个 jar 源 · ${svc.phase.value} ${svc.detail.value}',
              maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => showKmCardsSheet(context),
        );
      }),
    );
  }
}

Future<void> showKmCardsSheet(BuildContext context) {
  final svc = KmSelfCheck.to;
  svc.syncAutoPick();
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: Obx(() {
        final active = svc.activeCard.value;
        return ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: const Text('四卡源与启动自检'),
              subtitle: Text('${svc.phase.value} ${svc.detail.value}'
                  '${svc.listInfo.value.isEmpty ? '' : '\n${svc.listInfo.value}'}'),
            ),
            // 直播卡没配源就不显示（不内置直播源）
            for (final c in KmCard.values)
              if (c != KmCard.live || c.url != null)
              ListTile(
                autofocus: c == (active ?? KmCard.lite),
                enabled: c.url != null,
                leading: Icon(active == c ? Icons.radio_button_checked : Icons.radio_button_off),
                title: Text(c.label),
                subtitle: Text(c.url == null
                    ? '未配置'
                    : c == KmCard.live
                        ? 'm3u 直播源'
                        : '站点 ${svc.siteCount(c)} · 已跳过 ${svc.jarSkipped(c)} 个 jar 源'
                            '${c.group == null ? '' : ' · 列表 ${KmSources.versionOf(c.group!)}（${KmSources.sourceOf(c.group!)}）'}'),
                onTap: () {
                  svc.switchCard(c);
                  Navigator.of(ctx).pop();
                },
              ),
            SwitchListTile(
              secondary: const Icon(Icons.speed),
              title: const Text('恢复自动选源'),
              subtitle: Text(svc.autoPickOn.value
                  ? '每次启动测速后自动用最快的源'
                  : '已保留你手动选的源，打开后重新测速并自动选'),
              value: svc.autoPickOn.value,
              onChanged: svc.setAutoPick,
            ),
            ListTile(
              leading: const Icon(Icons.extension_outlined),
              title: const Text('内置模块'),
              subtitle: Text(KmModules.status.isEmpty
                  ? '未检测'
                  : KmModules.status.entries.map((e) => '${e.key}：${e.value}').join('  ')),
            ),
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('重新自检'),
              enabled: !svc.running.value,
              onTap: () {
                svc.start();
                Navigator.of(ctx).pop();
              },
            ),
          ],
        );
      }),
    ),
  );
}
