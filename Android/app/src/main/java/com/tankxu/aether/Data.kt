package com.tankxu.aether

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

private val io = Executors.newSingleThreadExecutor()
private val main = Handler(Looper.getMainLooper())

private fun writeAtomically(file: File, text: String) {
    io.execute {
        file.parentFile?.mkdirs()
        val tmp = File(file.path + ".tmp")
        tmp.writeText(text)
        tmp.renameTo(file)
    }
}

// MARK: - 个人资料

/**
 * 个人资料（像 Chrome 的多用户）：各自独立的网站数据（登录状态、Cookie）、标签页、历史记录和收藏。
 * 网站数据用 androidx.webkit 的 Profile（WebView 内核要支持 MULTI_PROFILE）。
 */
data class Profile(val id: String, var name: String, var avatar: Int) {
    val isDefault get() = id == DEFAULT_ID
    /** WebView 里的 Profile 名字 */
    val webProfileName get() = if (isDefault) androidx.webkit.Profile.DEFAULT_PROFILE_NAME else "p-$id"
    val dir: File get() = File(AetherApp.app.filesDir, "profiles/" + (if (isDefault) "default" else id))

    companion object {
        const val DEFAULT_ID = "default"
    }
}

object ProfileStore {
    private val file get() = File(AetherApp.app.filesDir, "profiles.json")
    val profiles = mutableListOf<Profile>()
    var current: Profile
        private set
    val listeners = mutableListOf<() -> Unit>()

    init {
        runCatching {
            val arr = JSONArray(file.readText())
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                profiles.add(Profile(o.getString("id"), o.getString("name"), o.optInt("avatar")))
            }
        }
        if (profiles.none { it.isDefault }) profiles.add(0, Profile(Profile.DEFAULT_ID, L("个人"), 0))
        current = profiles.firstOrNull { it.id == Prefs.currentProfile } ?: profiles[0]
    }

    fun setCurrent(id: String) {
        current = profiles.firstOrNull { it.id == id } ?: return
        Prefs.currentProfile = id
    }

    fun add(name: String, avatar: Int): Profile {
        val p = Profile(UUID.randomUUID().toString(), name, avatar)
        profiles.add(p)
        save()
        return p
    }

    fun update(profile: Profile) {
        save()
    }

    fun remove(id: String) {
        val p = profiles.firstOrNull { it.id == id } ?: return
        if (p.isDefault || p === current) return
        profiles.remove(p)
        save()
        p.dir.deleteRecursively()
        WebProfiles.delete(p.webProfileName)
    }

    private fun save() {
        val arr = JSONArray()
        for (p in profiles) arr.put(JSONObject().put("id", p.id).put("name", p.name).put("avatar", p.avatar))
        writeAtomically(file, arr.toString())
        listeners.forEach { it() }
    }
}

// MARK: - 历史记录

data class HistoryEntry(val id: String, val url: String, var title: String, var time: Long)

/** 每个个人资料一份，存成 JSON，最多保留 5000 条 */
object HistoryStore {
    val entries = mutableListOf<HistoryEntry>()
    private var profileDir: File? = null
    private val file get() = File(ProfileStore.current.dir, "history.json")
    private var pendingSave = false

    fun ensureLoaded() {
        if (profileDir == ProfileStore.current.dir) return
        profileDir = ProfileStore.current.dir
        entries.clear()
        runCatching {
            val arr = JSONArray(file.readText())
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                entries.add(HistoryEntry(o.getString("id"), o.getString("url"), o.optString("title"), o.getLong("time")))
            }
        }
    }

    fun record(url: String, title: String?) {
        ensureLoaded()
        if (!url.startsWith("http")) return
        val now = System.currentTimeMillis()
        // 同一网址短时间内重复访问只更新时间
        val last = entries.firstOrNull()
        if (last != null && last.url == url) {
            last.time = now
            if (!title.isNullOrBlank()) last.title = title
        } else {
            entries.add(0, HistoryEntry(UUID.randomUUID().toString(), url, title ?: "", now))
            if (entries.size > 5000) entries.subList(5000, entries.size).clear()
        }
        scheduleSave()
    }

    fun updateTitle(url: String?, title: String?) {
        if (url == null || title.isNullOrBlank()) return
        ensureLoaded()
        entries.firstOrNull { it.url == url }?.let { it.title = title; scheduleSave() }
    }

    fun remove(ids: Set<String>) {
        entries.removeAll { it.id in ids }
        scheduleSave()
    }

    fun clear(since: Long = 0) {
        entries.removeAll { it.time >= since }
        scheduleSave()
    }

    private fun scheduleSave() {
        if (pendingSave) return
        pendingSave = true
        main.postDelayed({
            pendingSave = false
            val arr = JSONArray()
            for (e in entries) arr.put(JSONObject().put("id", e.id).put("url", e.url).put("title", e.title).put("time", e.time))
            writeAtomically(file, arr.toString())
        }, 1000)
    }

    /** 地址栏联想：标题或网址包含输入的，按访问次数和时间排 */
    fun suggestions(query: String, limit: Int = 6): List<HistoryEntry> {
        ensureLoaded()
        val q = query.trim().lowercase()
        if (q.isEmpty()) return emptyList()
        val seen = HashSet<String>()
        return entries.filter {
            val host = displayHost(it.url) ?: ""
            (host.startsWith(q) || it.title.lowercase().contains(q) || it.url.lowercase().contains(q)) && seen.add(it.url)
        }.take(limit)
    }
}

// MARK: - 收藏（首页往左滑的网站列表）

data class WebApp(val id: String, var title: String, var url: String)

object AppLibrary {
    val apps = mutableListOf<WebApp>()
    private var profileDir: File? = null
    private val file get() = File(ProfileStore.current.dir, "apps.json")
    val listeners = mutableListOf<() -> Unit>()

    fun ensureLoaded() {
        if (profileDir == ProfileStore.current.dir) return
        profileDir = ProfileStore.current.dir
        apps.clear()
        if (file.exists()) {
            runCatching {
                val arr = JSONArray(file.readText())
                for (i in 0 until arr.length()) {
                    val o = arr.getJSONObject(i)
                    apps.add(WebApp(o.getString("id"), o.getString("title"), o.getString("url")))
                }
            }
        } else {
            // 只在尚未保存收藏时初始化；用户主动清空后不再补回
            apps += listOf(
                WebApp(UUID.randomUUID().toString(), "Google", "https://www.google.com/"),
                WebApp(UUID.randomUUID().toString(), "YouTube", "https://www.youtube.com/"),
                WebApp(UUID.randomUUID().toString(), "Hacker News", "https://news.ycombinator.com/"),
                WebApp(UUID.randomUUID().toString(), "Reddit", "https://www.reddit.com/"),
            )
            save()
        }
    }

    fun contains(url: String): Boolean {
        ensureLoaded()
        return apps.any { same(it.url, url) }
    }

    fun add(title: String, url: String): WebApp {
        ensureLoaded()
        val app = WebApp(UUID.randomUUID().toString(), title.ifBlank { displayHost(url) ?: url }, url)
        apps.add(app)
        save()
        return app
    }

    fun remove(url: String) {
        apps.removeAll { same(it.url, url) }
        save()
    }

    fun removeApp(app: WebApp) {
        apps.remove(app)
        save()
    }

    fun move(from: Int, to: Int) {
        if (from !in apps.indices || to !in apps.indices) return
        apps.add(to, apps.removeAt(from))
        save()
    }

    fun rename(app: WebApp, title: String) {
        app.title = title
        save()
    }

    private fun same(a: String, b: String) = a.trimEnd('/') == b.trimEnd('/')

    fun save() {
        val arr = JSONArray()
        for (a in apps) arr.put(JSONObject().put("id", a.id).put("title", a.title).put("url", a.url))
        writeAtomically(file, arr.toString())
        listeners.forEach { it() }
    }
}

// MARK: - 网站图标

/** 按域名缓存网站图标：WebView 回报的 favicon，或内置的几个默认网站图标 */
object FaviconStore {
    private val dir get() = File(AetherApp.app.cacheDir, "favicons")
    private val memory = HashMap<String, Bitmap?>()
    private val builtIn = mapOf(
        "google.com" to "home/google.png", "youtube.com" to "home/youtube.png", "m.youtube.com" to "home/youtube.png",
        "news.ycombinator.com" to "home/hackernews.png", "reddit.com" to "home/reddit.png",
    )

    private fun key(url: String?): String? = displayHost(url)?.lowercase()

    fun get(url: String?): Bitmap? {
        val k = key(url) ?: return null
        if (memory.containsKey(k)) return memory[k]
        val bmp = builtIn[k]?.let { path -> runCatching { AetherApp.app.assets.open(path).use { BitmapFactory.decodeStream(it) } }.getOrNull() }
            ?: File(dir, "$k.png").takeIf { it.exists() }?.let { BitmapFactory.decodeFile(it.path) }
        memory[k] = bmp
        return bmp
    }

    fun put(url: String?, icon: Bitmap) {
        val k = key(url) ?: return
        if (k in builtIn) return
        val old = memory[k]
        // 只用更清楚的那张
        if (old != null && old.width >= icon.width) return
        memory[k] = icon
        io.execute {
            dir.mkdirs()
            runCatching { File(dir, "$k.png").outputStream().use { icon.compress(Bitmap.CompressFormat.PNG, 100, it) } }
        }
    }
}
