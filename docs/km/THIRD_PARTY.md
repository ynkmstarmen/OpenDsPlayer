# 第三方代码说明（km fork）

## StreamBox（MIT）

- 来源：https://github.com/huangj17/StreamBox-APP （`client/android`，参考版本 2026-12-14 `452990b`）
- 许可：MIT License，Copyright (c) 2026 huangj17
- 用到的部分：
  - `android/app/src/main/java/com/github/catvod/crawler/{Spider,SpiderApi,SpiderDebug}.java`：CatVod 爬虫契约类，原样取自 StreamBox，km 另加了 `getActivity()`、`SpiderApi.multiReq`（真实 jar 会调用）。
  - `android/app/src/main/kotlin/com/dsplayer/ds_player/km/KmJarBridge.kt`：参考 StreamBox `SpiderRuntime`/`ArtifactStore` 的思路（DexClassLoader、`;md5;` 校验、只读缓存、ABI 过滤 so、`Init.init(Application)`、Proxy.proxy/Init.proxyInvoke 回退顺序）重写，未照搬其独立进程、WebView 嗅探与本地代理实现。

MIT 许可原文：

```
MIT License

Copyright (c) 2026 huangj17

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
