# 内置模块（ffmpeg）

CI（.github/workflows/km-arm64.yml）构建前从 ext/plugin_ffmpeg/app/src/main/ 复制 arm64 so 与 plugin.json 到本目录；仓库里不提交 so。
首次启动由 lib/km/km_modules.dart 解到 files/plugins/ 下，上游加载器按「files 目录安装」路径直接使用。
