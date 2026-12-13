import 'dart:io' show File, Platform;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show rootBundle;

import 'package:ds_player/services/player/kernel_plugin.dart';
import 'package:ds_player/services/plugin_center.dart';
import 'package:ds_player/services/plugin_center/plugin_descriptor.dart';
import 'package:ds_player/services/qjs_plugin/qjs_plugin_manager.dart';

/// km fork：MPV / QJS / FFmpeg 内置。
///
/// 三个模块的 so 由 CI 从 ext/plugin_*/jniLibs 复制进 `assets/km/native/<id>/`，
/// 首次启动解到 `files/plugins/<dir>/`——正是上游「插件中心 files 目录安装」的
/// 落盘位置，上游加载器（KernelPluginManager / QjsPluginManager /
/// FfmpegDecoderLoader 的 files 分支）原样识别，不改 gradle、不和 media_kit
/// AAR 的同名 so 打架。plugin.json 相同且 so 都在就跳过（升级 APK 后自动重解）。
abstract final class KmModules {
  static const _bundles = <String, (String, List<String>)>{
    'mpv': (MpvPluginDescriptor.dir, ['libmpv.so', 'libmedia_kit_native_event_loop.so']),
    'qjs': (QjsPluginDescriptor.dir, ['libquickjs_bridge.so']),
    'ffmpeg': ('ffmpeg', [
      'libc++_shared.so',
      'libavutil.so',
      'libswresample.so',
      'libswscale.so',
      'libavcodec.so',
      'libavformat.so',
      'libavfilter.so',
      'libavdevice.so',
      'libffmpegJNI.so',
    ]),
  };

  /// 模块状态（设置/四卡面板展示）：id → 内置/未打包/失败原因
  static final status = <String, String>{};

  static Future<void> ensureExtracted() async {
    if (!Platform.isAndroid) return;
    // 打包的是 arm64 so；其它 ABI 进程解出来也加载不了
    if (DeviceAbis.processAbi() != 'arm64-v8a') {
      status['all'] = '当前进程不是 arm64，内置模块不可用';
      return;
    }
    var changed = false;
    for (final e in _bundles.entries) {
      final (dirName, libs) = e.value;
      final base = 'assets/km/native/${e.key}';
      String meta;
      try {
        meta = await rootBundle.loadString('$base/plugin.json');
      } catch (_) {
        status[e.key] = '未打包';
        continue;
      }
      try {
        final dir = await PluginCenter.filesPluginDir(plugin: dirName);
        final metaFile = File('${dir.path}/plugin.json');
        final same = metaFile.existsSync() &&
            metaFile.readAsStringSync() == meta &&
            libs.every((l) => File('${dir.path}/$l').existsSync());
        if (!same) {
          dir.createSync(recursive: true);
          for (final l in libs) {
            final bytes = (await rootBundle.load('$base/$l')).buffer.asUint8List();
            final tmp = File('${dir.path}/$l.tmp');
            tmp.writeAsBytesSync(bytes, flush: true);
            tmp.renameSync('${dir.path}/$l');
          }
          metaFile.writeAsStringSync(meta, flush: true);
          changed = true;
        }
        status[e.key] = '已内置';
      } catch (err) {
        status[e.key] = '解压失败：$err';
        debugPrint('[km] module ${e.key} extract failed: $err');
      }
    }
    if (changed) {
      KernelPluginManager.invalidateInfo();
      await QjsPluginManager.instance.invalidateInfo();
    }
  }
}
