package com.dsplayer.ds_player.km

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import android.app.Activity
import com.github.catvod.crawler.Spider
import com.github.catvod.crawler.SpiderApi
import dalvik.system.DexClassLoader
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.lang.reflect.InvocationTargetException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.zip.ZipFile

/**
 * km fork：TVBox jar（csp_*）爬虫宿主。MethodChannel `km/jar`：
 * - `call {site, method, args}` → Spider 六方法 + action，返回爬虫原样 JSON 字符串
 * - `proxy {site, params}` → Spider.proxy / Proxy.proxy / Init.proxyInvoke，返回 {status,type,body,headers}
 *
 * site = {key, api: "csp_类名@jar地址", ext}。jar 下载缓存到 codeCacheDir（`;md5;` 声明时校验，
 * 只读后 DexClassLoader 加载，父加载器 = 本体，crawler 契约类/OkHttp/Gson 由本体提供）。
 * 每个站点（api+ext+key）一个实例、一个串行线程，调用 30 秒超时。
 * 思路参考 StreamBox（huangj17/StreamBox-APP，MIT）的 SpiderRuntime/ArtifactStore。
 * shortcut: 与主进程同进程运行（StreamBox 用独立 :spider 进程），爬虫 JNI 崩溃会带崩 App；真机发现再拆进程。
 */
object KmJarBridge {
    private const val TAG = "KmJar"
    private const val TIMEOUT_S = 30L
    private const val MAX_JAR = 64L shl 20
    private const val MAX_BODY = 32L shl 20

    private lateinit var app: Context
    private val main = Handler(Looper.getMainLooper())
    private val pool: ExecutorService = Executors.newCachedThreadPool()
    private val loaders = ConcurrentHashMap<String, DexClassLoader>()
    private val entries = ConcurrentHashMap<String, Entry>()

    private class Entry(val cls: String, val jar: String, val key: String, val ext: String) {
        val exec: ExecutorService = Executors.newSingleThreadExecutor()
        @Volatile var spider: Spider? = null
        @Volatile var loader: ClassLoader? = null
    }

    /** 本地网关端口（Dart 每次调用随 site 带来；爬虫拼 http://127.0.0.1:<port>/proxy 用） */
    @Volatile private var gwPort = 9978

    private val api = object : SpiderApi {
        override fun getAddress(local: Boolean): String = "http://127.0.0.1:$gwPort/"
        override fun getPort(): String = gwPort.toString()
        override fun log(message: String) { Log.d(TAG, message) }
        override fun webParse(url: String, headers: String): String = "" // shortcut: 不做 WebView 嗅探，交给播放器侧 parse 流程
        override fun multiReq(requests: com.google.gson.JsonArray): String = "" // shortcut: 批量请求未实现
    }

    fun register(act: Activity, messenger: BinaryMessenger) {
        app = act.applicationContext
        Spider.kmSetActivity(act)
        MethodChannel(messenger, "km/jar").setMethodCallHandler { call, result ->
            pool.execute {
                try {
                    val site = call.argument<Map<String, Any?>>("site") ?: error("缺少 site")
                    (site["port"] as? Number)?.let { gwPort = it.toInt() }
                    val out: Any? = when (call.method) {
                        "call" -> invoke(site, call.argument<String>("method") ?: "", call.argument<List<Any?>>("args") ?: emptyList())
                        "proxy" -> proxy(site, call.argument<Map<String, String>>("params") ?: emptyMap())
                        else -> { main.post { result.notImplemented() }; return@execute }
                    }
                    main.post { result.success(out) }
                } catch (e: Throwable) {
                    val c = rootCause(e)
                    Log.w(TAG, "${call.method} failed", c)
                    main.post { result.error("JAR", "${c.javaClass.simpleName}: ${c.message}", null) }
                }
            }
        }
    }

    private fun rootCause(e: Throwable): Throwable {
        var c = e
        while (true) {
            c = when {
                c is InvocationTargetException && c.targetException != null -> c.targetException
                c is java.util.concurrent.ExecutionException && c.cause != null -> c.cause!!
                else -> return c
            }
        }
    }

    // ---------- 调用 ----------

    @Suppress("UNCHECKED_CAST")
    private fun invoke(site: Map<String, Any?>, method: String, a: List<Any?>): String? {
        val e = entryOf(site)
        return run(e) { sp ->
            when (method) {
                "home" -> sp.homeContent(a.getOrNull(0) as? Boolean ?: true)
                "homeVod" -> sp.homeVideoContent()
                "category" -> sp.categoryContent(a[0].toString(), a[1].toString(), a.getOrNull(2) as? Boolean ?: true,
                    HashMap((a.getOrNull(3) as? Map<String, Any?>)?.mapValues { it.value?.toString() ?: "" } ?: emptyMap()))
                "detail" -> sp.detailContent((a[0] as List<Any?>).map { it.toString() })
                "search" -> sp.searchContent(a[0].toString(), a.getOrNull(1) as? Boolean ?: false, a.getOrNull(2)?.toString() ?: "1")
                "play" -> sp.playerContent(a[0].toString(), a[1].toString(), (a.getOrNull(2) as? List<Any?>)?.map { it.toString() } ?: emptyList())
                "action" -> sp.action(a[0].toString())
                else -> error("未知方法 $method")
            }
        }
    }

    private fun entryOf(site: Map<String, Any?>): Entry {
        val api = site["api"]?.toString() ?: ""
        val at = api.indexOf('@')
        require(api.startsWith("csp_") && at > 4) { "不是 jar 源：$api" }
        val key = site["key"]?.toString() ?: ""
        val ext = site["ext"]?.toString() ?: ""
        return entries.getOrPut(sha("SHA-1", "$api|$ext|$key")) {
            Entry(api.substring(0, at), api.substring(at + 1), key, ext)
        }
    }

    /** 在站点自己的串行线程里执行；首次调用顺带下载 jar、Init.init、spider.init（失败下次重试） */
    private fun <T> run(e: Entry, block: (Spider) -> T): T {
        val f = e.exec.submit(Callable {
            val sp = e.spider ?: create(e).also { e.spider = it }
            Thread.currentThread().contextClassLoader = e.loader
            block(sp)
        })
        try {
            return f.get(TIMEOUT_S, TimeUnit.SECONDS)
        } catch (t: TimeoutException) {
            f.cancel(true)
            throw TimeoutException("jar 源 ${TIMEOUT_S}s 无响应")
        }
    }

    private fun create(e: Entry): Spider {
        val loader = loaderOf(e.jar)
        e.loader = loader
        Thread.currentThread().contextClassLoader = loader
        synchronized(loader) {
            // 包级初始化每个 jar 一次；Init 实现会把它强转成 Application，必须给真实 Application
            if (initedJars.add(e.jar)) runCatching {
                loader.loadClass("com.github.catvod.spider.Init").getMethod("init", Context::class.java).invoke(null, app)
            }.onFailure { if (it !is ClassNotFoundException && it !is NoSuchMethodException) Log.w(TAG, "Init.init", rootCause(it)) }
        }
        val name = e.cls.removePrefix("csp_")
        val obj = try {
            loader.loadClass(if (name.contains('.')) name else "com.github.catvod.spider.$name").getDeclaredConstructor().newInstance()
        } catch (cnf: ClassNotFoundException) {
            loader.loadClass("com.github.catvod.spider.Init").getMethod("getSpider", String::class.java).invoke(null, name) ?: throw cnf
        }
        val sp = obj as? Spider ?: error("${e.cls} 不是 CatVod Spider（${obj.javaClass.superclass?.name}）")
        sp.siteKey = e.key
        sp.initApi(api)
        sp.init(app, e.ext)
        return sp
    }

    private val initedJars = ConcurrentHashMap.newKeySet<String>()

    // ---------- 代理（网关 /proxy 转发） ----------

    @Suppress("UNCHECKED_CAST")
    private fun proxy(site: Map<String, Any?>, params: Map<String, String>): Map<String, Any?> {
        val e = entryOf(site)
        if (e.spider == null) run(e) { }
        // 不进站点串行线程：播放器会并发拉分片，爬虫 proxy 多为静态方法
        Thread.currentThread().contextClassLoader = e.loader
        val loader = e.loader!!
        val r = (e.spider!!.proxy(params)
            ?: runCatching { loader.loadClass("com.github.catvod.spider.Proxy").getMethod("proxy", Map::class.java).invoke(null, params) }.getOrNull()
            ?: loader.loadClass("com.github.catvod.spider.Init").getMethod("proxyInvoke", Map::class.java).invoke(null, params)) as? Array<Any?>
            ?: error("代理无响应")
        val body: ByteArray = when (val b = r.getOrNull(2)) {
            is ByteArray -> b
            is InputStream -> b.use { readBounded(it, MAX_BODY) }
            null -> ByteArray(0)
            else -> b.toString().toByteArray()
        }
        val headers = (r.getOrNull(3) as? Map<Any?, Any?>)?.entries?.associate { it.key.toString() to it.value.toString() } ?: emptyMap()
        return mapOf("status" to ((r[0] as? Number)?.toInt() ?: 200), "type" to (r.getOrNull(1)?.toString() ?: "application/octet-stream"),
            "body" to body, "headers" to headers)
    }

    // ---------- jar 下载与缓存 ----------

    private fun loaderOf(spec: String): DexClassLoader = loaders[spec] ?: synchronized(loaders) {
        loaders[spec] ?: buildLoader(spec).also { loaders[spec] = it }
    }

    private fun buildLoader(spec: String): DexClassLoader {
        val parts = spec.split(';')
        var url = parts[0].trim()
        val md5 = if (parts.size >= 3 && parts[1].equals("md5", true)) parts[2].trim().lowercase() else null
        val img = url.startsWith("img+")
        if (img) url = url.removePrefix("img+")
        require(url.startsWith("http://") || url.startsWith("https://")) { "jar 地址不支持：$url" }
        val dir = File(app.codeCacheDir, "km_jar/" + sha("SHA-1", url)).apply { mkdirs() }
        val jar = File(dir, "spider.jar")
        val cachedOk = jar.isFile && (if (md5 != null) sha("MD5", jar.readBytes()) == md5
            else System.currentTimeMillis() - jar.lastModified() < 6 * 3600_000L)
        if (!cachedOk) {
            try {
                var bytes = download(url)
                if (img) bytes = imgJar(bytes)
                check(md5 == null || sha("MD5", bytes) == md5) { "jar MD5 不符" }
                val tmp = File(dir, "dl.tmp").apply { delete(); writeBytes(bytes) }
                ZipFile(tmp).use { z -> check(z.getEntry("classes.dex") != null) { "jar 里没有 classes.dex（不是 Android 包）" } }
                jar.delete()
                check(tmp.renameTo(jar)) { "jar 缓存写入失败" }
            } catch (t: Throwable) {
                // 离线/源站挂了：有旧缓存（且无 md5 要求）就继续用
                if (!jar.isFile || md5 != null) throw t
                Log.w(TAG, "jar 下载失败，用旧缓存：$url", t)
            }
        }
        jar.setReadOnly() // Android 14+ 动态加载要求只读
        val lib = File(dir, "lib").apply { mkdirs() }
        extractNatives(jar, lib)
        return DexClassLoader(jar.path, dir.path, lib.path, KmJarBridge::class.java.classLoader)
    }

    /** img+ 写法：图片尾部 `**` 后面是 base64 的 jar */
    private fun imgJar(b: ByteArray): ByteArray {
        val s = String(b, Charsets.ISO_8859_1)
        val i = s.lastIndexOf("**")
        require(i >= 0) { "img+ jar 里找不到 **" }
        return Base64.decode(s.substring(i + 2).trim(), Base64.DEFAULT)
    }

    private fun extractNatives(jar: File, lib: File) {
        ZipFile(jar).use { z ->
            for (en in z.entries()) {
                if (!en.name.endsWith(".so")) continue
                val bytes = z.getInputStream(en).use { readBounded(it, 32L shl 20) }
                // 只要 64 位 ARM ELF（本包只编 arm64）
                if (bytes.size < 20 || bytes[4].toInt() != 2 || ((bytes[18].toInt() and 255) or ((bytes[19].toInt() and 255) shl 8)) != 183) continue
                val f = File(lib, en.name.substringAfterLast('/'))
                if (!f.exists()) f.writeBytes(bytes)
            }
        }
    }

    private fun download(start: String): ByteArray {
        var url = URL(start)
        repeat(6) {
            val c = url.openConnection() as HttpURLConnection
            c.instanceFollowRedirects = false // 手动跟随：http↔https 跨协议跳转系统不跟
            c.connectTimeout = 10_000; c.readTimeout = 20_000
            c.setRequestProperty("User-Agent", "okhttp/4.12.0")
            try {
                val code = c.responseCode
                if (code in 300..399) { url = URL(url, c.getHeaderField("Location") ?: error("重定向缺 Location")); return@repeat }
                check(code in 200..299) { "jar 下载 HTTP $code" }
                return c.inputStream.use { readBounded(it, MAX_JAR) }
            } finally { c.disconnect() }
        }
        error("jar 重定向过多")
    }

    private fun readBounded(input: InputStream, limit: Long): ByteArray {
        val out = ByteArrayOutputStream(); val b = ByteArray(16384); var n: Int; var total = 0L
        while (input.read(b).also { n = it } >= 0) { total += n; check(total <= limit) { "数据超过 ${limit shr 20}MB" }; out.write(b, 0, n) }
        return out.toByteArray()
    }

    private fun sha(alg: String, s: String) = sha(alg, s.toByteArray())
    private fun sha(alg: String, b: ByteArray) = MessageDigest.getInstance(alg).digest(b).joinToString("") { "%02x".format(it) }
}
