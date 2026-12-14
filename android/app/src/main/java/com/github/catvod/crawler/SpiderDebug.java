// km fork：CatVod 爬虫二进制契约（jar 里的 csp_* 类继承它，包名/方法签名不能改）。
// 取自 StreamBox (huangj17/StreamBox-APP, MIT, Copyright (c) 2026 huangj17)，见 docs/km/THIRD_PARTY.md。
package com.github.catvod.crawler;
import android.util.Log;

public final class SpiderDebug {
    public static void log(String message) { if (message != null) Log.d("Spider", message); }
    public static void log(Throwable error) { if (error != null) Log.e("Spider", "Plugin error", error); }
    public static void log(String tag, String message, Object... args) {
        if (message != null) Log.d(tag, args.length == 0 ? message : String.format(message, args));
    }
}
