package com.tankxu.aether

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.webkit.WebSettings
import android.webkit.WebView
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.WebMessageCompat
import androidx.webkit.WebSettingsCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

// MARK: - WebView 的个人资料（网站数据隔离）

object WebProfiles {
    val supported: Boolean by lazy { WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE) }
    const val INCOGNITO = "incognito"

    /** 必须在 WebView 刚创建、调用其他方法之前 */
    fun apply(webView: WebView, name: String) {
        if (!supported) return
        androidx.webkit.ProfileStore.getInstance().getOrCreateProfile(name)
        WebViewCompat.setProfile(webView, name)
    }

    fun delete(name: String) {
        if (!supported) return
        runCatching { androidx.webkit.ProfileStore.getInstance().deleteProfile(name) }
    }
}

// MARK: - 注入脚本和消息通道
//
// iOS 版的脚本通过 window.webkit.messageHandlers.<名字>.postMessage 和原生通信。Android 上用 androidx.webkit 的
// WebMessageListener：每个 frame 里有一个 __aetherNative 对象，注入时把脚本里的 window.webkit 换成闭包里的同名替身，
// 页面上不会多出 window.webkit（否则网站会以为自己在 iOS 上）。

object WebBridge {
    const val OBJECT = "__aetherNative"

    data class Message(val webView: WebView, val handler: String, val body: JSONObject, val reply: JavaScriptReplyProxy, val isMainFrame: Boolean)

    val available: Boolean by lazy {
        WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER) &&
            WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)
    }

    private var script: String? = null

    private fun asset(context: Context, path: String) = context.assets.open(path).bufferedReader().use { it.readText() }

    private fun build(context: Context): String {
        script?.let { return it }
        fun adapt(src: String) = src.replace("window.webkit", "__aetherWK")
        val player = adapt(asset(context, "shared/aether-player.js"))
        val chrome = adapt(asset(context, "shared/aether-chrome.js"))
        val s = """
(() => {
  const N = window.$OBJECT;
  if (!N) return;
  try { delete window.$OBJECT; } catch (_) {}
  const __aetherWK = { messageHandlers: new Proxy({}, { get: (_, h) => ({
    postMessage: (b) => { try { N.postMessage(JSON.stringify({ h: String(h), b: b })); } catch (_) {} },
  }) }) };
  N.addEventListener('message', (e) => {
    let m; try { m = JSON.parse(e.data); } catch (_) { return; }
    const parts = String(m.fn || '').split('.');
    let o = window;
    for (let i = 0; i < parts.length - 1 && o; i++) o = o[parts[i]];
    const f = o && o[parts[parts.length - 1]];
    if (typeof f === 'function') { try { f.apply(o, m.args || []); } catch (_) {} }
  });
$player
  if (window.top === window) {
    const runChrome = () => {
$chrome
    };
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', runChrome, { once: true });
    else runChrome();
  }
})();
"""
        script = s
        return s
    }

    @SuppressLint("RequiresFeature")
    fun install(webView: WebView, onMessage: (Message) -> Unit) {
        if (!available) return
        WebViewCompat.addWebMessageListener(webView, OBJECT, setOf("*")) { view, message: WebMessageCompat, _: Uri, isMainFrame, reply ->
            val data = message.data ?: return@addWebMessageListener
            val o = runCatching { JSONObject(data) }.getOrNull() ?: return@addWebMessageListener
            val body = o.optJSONObject("b") ?: JSONObject()
            onMessage(Message(view, o.optString("h"), body, reply, isMainFrame))
        }
        WebViewCompat.addDocumentStartJavaScript(webView, build(webView.context), setOf("*"))
    }

    /** 调用某个 frame 里的函数（frame 由它发来消息时的 reply 指定） */
    fun call(reply: JavaScriptReplyProxy, fn: String, vararg args: Any?) {
        val arr = JSONArray()
        args.forEach { arr.put(it ?: JSONObject.NULL) }
        runCatching { reply.postMessage(JSONObject().put("fn", fn).put("args", arr).toString()) }
    }
}

// MARK: - User-Agent

object UserAgents {
    private var base: String? = null

    /** 去掉 WebView 标记（; wv、Version/4.0），让网站当作普通 Chrome（否则 Google 登录等会拒绝） */
    fun mobile(context: Context): String {
        base?.let { return it }
        val ua = WebSettings.getDefaultUserAgent(context)
            .replace("; wv)", ")")
            .replace(Regex("Version/\\d+\\.\\d+ "), "")
        base = ua
        return ua
    }

    fun desktop(context: Context): String {
        val chrome = Regex("Chrome/([\\d.]+)").find(mobile(context))?.groupValues?.get(1) ?: "131.0.0.0"
        return "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/$chrome Safari/537.36"
    }
}

// MARK: - 标签页

class Tab(
    val id: String = UUID.randomUUID().toString(),
    val isIncognito: Boolean,
    /** 还没创建 WebView 的标签页（恢复的会话）先只记网址 */
    var pendingUrl: String? = null,
    var title: String = "",
) {
    var webView: WebView? = null
    var url: String? = pendingUrl
    var progress = 100
    var isLoading = false
    var chromeColor: Int? = null
    var prefersDesktop = false
    var snapshot: Bitmap? = null
    var canGoBack = false
    var canGoForward = false
    /** 主文档是直接打开的文件（视频、音频、PDF…） */
    val isFileDocument: Boolean
        get() {
            val path = url?.let { Uri.parse(it).path?.lowercase() } ?: return false
            return FILE_EXTENSIONS.any { path.endsWith(".$it") }
        }

    val isBlank: Boolean get() = url.isNullOrEmpty() || url == "about:blank"

    companion object {
        val FILE_EXTENSIONS = setOf("mp4", "m4v", "mov", "webm", "mkv", "mp3", "m4a", "aac", "wav", "flac", "ogg", "pdf", "zip", "apk", "dmg", "rar", "7z")
    }
}

/** 标签页列表；普通标签页按个人资料保存会话，无痕标签页不保存 */
class TabManager(private val listener: Listener) {
    interface Listener {
        fun createWebView(tab: Tab): WebView
        fun onTabSelected(tab: Tab?, previous: Tab?)
        fun onTabsChanged()
    }

    val tabs = mutableListOf<Tab>()
    var current: Tab? = null
        private set

    fun tabs(incognito: Boolean) = tabs.filter { it.isIncognito == incognito }

    fun open(url: String?, incognito: Boolean, select: Boolean = true, after: Tab? = null): Tab {
        val tab = Tab(isIncognito = incognito, pendingUrl = url)
        val index = after?.let { tabs.indexOf(it) }?.takeIf { it >= 0 }?.plus(1) ?: tabs.size
        tabs.add(index, tab)
        if (select) select(tab) else listener.onTabsChanged()
        save()
        return tab
    }

    fun ensureWebView(tab: Tab): WebView {
        tab.webView?.let { return it }
        val webView = listener.createWebView(tab)
        tab.webView = webView
        tab.pendingUrl?.let { webView.loadUrl(it) }
        tab.pendingUrl = null
        return webView
    }

    fun select(tab: Tab) {
        val previous = current
        current = tab
        ensureWebView(tab)
        listener.onTabSelected(tab, previous)
        listener.onTabsChanged()
        save()
    }

    fun close(tab: Tab) {
        val index = tabs.indexOf(tab)
        if (index < 0) return
        tabs.removeAt(index)
        tab.webView?.let { it.stopLoading(); it.destroy() }
        tab.webView = null
        if (tab.isIncognito && tabs(true).isEmpty()) dropIncognitoData()
        if (current === tab) {
            current = null
            // 选同模式里相邻的标签页
            val same = tabs.filter { it.isIncognito == tab.isIncognito }
            val next = same.getOrNull((index - tabs.indexOfFirst { it.isIncognito == tab.isIncognito }.coerceAtLeast(0)).coerceAtMost(same.size - 1).coerceAtLeast(0))
            if (next != null) select(next) else listener.onTabSelected(null, tab)
        }
        listener.onTabsChanged()
        save()
    }

    fun closeAll(incognito: Boolean) {
        tabs(incognito).forEach { tab ->
            tabs.remove(tab)
            tab.webView?.destroy()
            tab.webView = null
            if (current === tab) current = null
        }
        if (incognito) dropIncognitoData()
        listener.onTabsChanged()
        save()
    }

    /** 关掉最后一个无痕标签页：丢掉无痕的网站数据 */
    private fun dropIncognitoData() {
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            if (tabs(true).isEmpty()) WebProfiles.delete(WebProfiles.INCOGNITO)
        }, 500)
    }

    // 会话

    private val sessionFile get() = File(ProfileStore.current.dir, "session.json")

    fun save() {
        val arr = JSONArray()
        for (t in tabs(false)) {
            val url = t.webView?.url ?: t.url ?: t.pendingUrl
            arr.put(JSONObject().put("url", url ?: "").put("title", t.title))
        }
        val selected = tabs(false).indexOf(current).coerceAtLeast(-1)
        val o = JSONObject().put("tabs", arr).put("selected", selected)
        val file = sessionFile
        file.parentFile?.mkdirs()
        runCatching { file.writeText(o.toString()) }
    }

    fun restore() {
        val o = runCatching { JSONObject(sessionFile.readText()) }.getOrNull() ?: return
        val arr = o.optJSONArray("tabs") ?: return
        for (i in 0 until arr.length()) {
            val t = arr.getJSONObject(i)
            val url = t.optString("url").takeIf { it.isNotEmpty() && it != "about:blank" }
            tabs.add(Tab(isIncognito = false, pendingUrl = url, title = t.optString("title")))
        }
        val selected = o.optInt("selected", tabs.size - 1)
        tabs.getOrNull(selected)?.let { select(it) } ?: tabs.lastOrNull()?.let { select(it) }
    }

    /** 切换个人资料：关掉普通标签页（它们属于原来的个人资料） */
    fun unloadNormalTabs() {
        save()
        for (tab in tabs(false)) {
            tab.webView?.destroy()
            tab.webView = null
            if (current === tab) current = null
        }
        tabs.removeAll { !it.isIncognito }
    }
}

@SuppressLint("SetJavaScriptEnabled", "RequiresFeature")
fun configure(webView: WebView, tab: Tab) {
    val s = webView.settings
    s.javaScriptEnabled = true
    s.domStorageEnabled = true
    s.databaseEnabled = true
    s.mediaPlaybackRequiresUserGesture = true
    s.setSupportMultipleWindows(true)
    s.javaScriptCanOpenWindowsAutomatically = true
    s.loadWithOverviewMode = true
    s.useWideViewPort = true
    s.builtInZoomControls = true
    s.displayZoomControls = false
    s.setSupportZoom(true)
    s.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
    s.userAgentString = if (tab.prefersDesktop) UserAgents.desktop(webView.context) else UserAgents.mobile(webView.context)
    if (WebViewFeature.isFeatureSupported(WebViewFeature.ALGORITHMIC_DARKENING)) {
        WebSettingsCompat.setAlgorithmicDarkeningAllowed(s, false)
    }
    webView.isVerticalScrollBarEnabled = false
    webView.isHorizontalScrollBarEnabled = false
    webView.overScrollMode = WebView.OVER_SCROLL_IF_CONTENT_SCROLLS
}
