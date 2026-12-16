package com.tankxu.aether

import android.app.Application
import android.content.Context
import android.content.SharedPreferences
import android.net.Uri
import java.util.Locale

class AetherApp : Application() {
    override fun onCreate() {
        super.onCreate()
        app = this
        Strings.load(this)
    }

    companion object {
        lateinit var app: AetherApp
            private set
    }
}

// MARK: - 本地化
//
// 和 iOS 版一样以中文原文作 key：直接读 iOS 的 *.lproj/Localizable.strings（构建时拷进 assets/shared），
// Android 独有的文案放在 assets/l10n/<语言>.strings。找不到译文就显示中文原文。

object Strings {
    private val table = HashMap<String, String>()

    fun load(context: Context) {
        val lang = lproj(Locale.getDefault()) ?: return
        for (path in listOf("shared/$lang.lproj/Localizable.strings", "l10n/$lang.strings")) {
            runCatching { context.assets.open(path).bufferedReader().use { parse(it.readText()) } }
        }
    }

    /** 系统语言 → iOS 的 lproj 名；简体中文返回 null（原文就是简体） */
    private fun lproj(locale: Locale): String? {
        val language = locale.language
        if (language == "zh") {
            val traditional = locale.script == "Hant" || locale.country in setOf("TW", "HK", "MO")
            return if (traditional) "zh-Hant" else null
        }
        return if (language in setOf("en", "es", "fr", "ja", "ko")) language else "en"
    }

    private val entry = Regex("^\\s*\"((?:[^\"\\\\]|\\\\.)*)\"\\s*=\\s*\"((?:[^\"\\\\]|\\\\.)*)\"\\s*;", RegexOption.MULTILINE)

    private fun parse(text: String) {
        for (m in entry.findAll(text)) table[unescape(m.groupValues[1])] = unescape(m.groupValues[2])
    }

    private fun unescape(s: String) = s.replace("\\n", "\n").replace("\\\"", "\"").replace("\\\\", "\\")

    fun get(key: String): String = table[key] ?: key
}

/** iOS 的 L("…")：%@ 当作 %s */
fun L(key: String, vararg args: Any?): String {
    val text = Strings.get(key)
    if (args.isEmpty()) return text
    return runCatching { String.format(text.replace("%@", "%s").replace("%ld", "%d"), *args) }.getOrDefault(text)
}

// MARK: - 设置

enum class Side { LEFT, RIGHT }

enum class SearchEngine(val title: String, val base: String, val param: String) {
    GOOGLE("Google", "https://www.google.com/search", "q"),
    BING("Bing", "https://www.bing.com/search", "q"),
    BAIDU("百度", "https://www.baidu.com/s", "wd"),
    DUCKDUCKGO("DuckDuckGo", "https://duckduckgo.com/", "q");

    val displayName: String get() = L(title)

    fun searchUrl(query: String): String = Uri.parse(base).buildUpon().appendQueryParameter(param, query).build().toString()
}

object Prefs {
    private val p: SharedPreferences by lazy { AetherApp.app.getSharedPreferences("settings", Context.MODE_PRIVATE) }

    var searchEngine: SearchEngine
        get() = runCatching { SearchEngine.valueOf(p.getString("searchEngine", "GOOGLE")!!) }.getOrDefault(SearchEngine.GOOGLE)
        set(v) = p.edit().putString("searchEngine", v.name).apply()

    var autoRotate: Boolean
        get() = p.getBoolean("autoRotate", true)
        set(v) = p.edit().putBoolean("autoRotate", v).apply()

    var autoPiP: Boolean
        get() = p.getBoolean("autoPiP", true)
        set(v) = p.edit().putBoolean("autoPiP", v).apply()

    var alwaysShowProgress: Boolean
        get() = p.getBoolean("alwaysShowProgress", false)
        set(v) = p.edit().putBoolean("alwaysShowProgress", v).apply()

    var railSide: Side
        get() = if (p.getString("railSide", "RIGHT") == "LEFT") Side.LEFT else Side.RIGHT
        set(v) = p.edit().putString("railSide", v.name).apply()

    var handleSide: Side
        get() = if (p.getString("handleSide", "RIGHT") == "LEFT") Side.LEFT else Side.RIGHT
        set(v) = p.edit().putString("handleSide", v.name).apply()

    /** 竖线中心在安全区里的相对高度 */
    var handleY: Float
        get() = p.getFloat("handleY", 0.72f)
        set(v) = p.edit().putFloat("handleY", v.coerceIn(0f, 1f)).apply()

    var currentProfile: String
        get() = p.getString("currentProfile", "")!!
        set(v) = p.edit().putString("currentProfile", v).apply()

    fun strings(key: String): MutableSet<String> = p.getStringSet(key, emptySet())!!.toMutableSet()
    fun setStrings(key: String, value: Set<String>) = p.edit().putStringSet(key, value).apply()
}

/** 按网站的开关（禁止跳转 App、禁止弹出新标签页）：存域名，去掉 www. */
class HostPolicy(private val key: String) {
    fun isBlocked(host: String?): Boolean = host != null && normalize(host) in Prefs.strings(key)
    fun setBlocked(host: String, blocked: Boolean) {
        val set = Prefs.strings(key)
        if (blocked) set.add(normalize(host)) else set.remove(normalize(host))
        Prefs.setStrings(key, set)
    }

    companion object {
        fun normalize(host: String) = host.lowercase().removePrefix("www.")
    }
}

val AppLinkPolicy = HostPolicy("appLinksBlocked")
val PopupPolicy = HostPolicy("popupsBlocked")

object URLResolver {
    /** 地址栏输入 → 网址；不像网址的按搜索处理 */
    fun resolve(input: String): String? {
        val text = input.trim()
        if (text.isEmpty()) return null
        val uri = Uri.parse(text)
        val scheme = uri.scheme?.lowercase()
        if ((scheme == "http" || scheme == "https") && !uri.host.isNullOrEmpty()) return text
        if (scheme == "about") return text
        if (!text.contains(" ")) {
            val lower = text.lowercase()
            if (lower.startsWith("localhost") || isIPv4Host(lower)) return "http://$text"
            val host = Uri.parse("https://$text").host
            if (host != null && looksLikeDomain(host)) return "https://$text"
        }
        return Prefs.searchEngine.searchUrl(text)
    }

    private fun looksLikeDomain(host: String): Boolean {
        val parts = host.split(".")
        if (parts.size < 2 || parts.any { it.isEmpty() }) return false
        val tld = parts.last()
        return tld.length >= 2 && tld.all { it.isLetter() }
    }

    private fun isIPv4Host(text: String): Boolean {
        val host = text.substringBefore("/").substringBefore(":")
        val parts = host.split(".")
        return parts.size == 4 && parts.all { it.toIntOrNull()?.let { n -> n in 0..255 } == true }
    }
}

fun displayHost(url: String?): String? {
    val host = url?.let { Uri.parse(it).host } ?: return null
    return host.removePrefix("www.")
}
