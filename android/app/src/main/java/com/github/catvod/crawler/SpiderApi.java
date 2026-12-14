// km fork：CatVod 爬虫二进制契约（jar 里的 csp_* 类继承它，包名/方法签名不能改）。
// 取自 StreamBox (huangj17/StreamBox-APP, MIT, Copyright (c) 2026 huangj17)，见 docs/km/THIRD_PARTY.md。
package com.github.catvod.crawler;

/** Legacy CatVod host callbacks used by Android Spider bundles. */
public interface SpiderApi {
    String getAddress(boolean local);
    String getPort();
    void log(String message);
    String webParse(String url, String headers);
    // km fork：xyq/xbpq 系 jar 会调用
    String multiReq(com.google.gson.JsonArray requests);
}
