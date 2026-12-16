package com.tankxu.aether

import android.annotation.SuppressLint
import android.app.AlertDialog
import android.app.DownloadManager
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Environment
import android.text.InputType
import android.text.format.DateUtils
import android.view.Gravity
import android.view.View
import android.webkit.CookieManager
import android.webkit.URLUtil
import android.webkit.WebStorage
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import java.util.Calendar

// MARK: - 历史记录

@SuppressLint("ViewConstructor")
class HistoryPanel(context: Context, insets: () -> Pair<Int, Int>) : SheetPanel(context, L("历史记录"), insets = insets) {
    var onOpen: ((String) -> Unit)? = null
    private val search = EditText(context)
    private val list = LinearLayout(context)

    init {
        search.hint = L("搜索")
        search.isSingleLine = true
        search.setTextColor(Palette.label(dark))
        search.setHintTextColor(Palette.secondary(dark))
        search.textSize = 16f
        search.setPadding(dp(14), dp(10), dp(14), dp(10))
        search.background = android.graphics.drawable.GradientDrawable().apply { cornerRadius = dp(12f); setColor(if (dark) Color.rgb(44, 44, 46) else Color.rgb(227, 227, 232)) }
        search.addTextChangedListener(object : android.text.TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
            override fun onTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
            override fun afterTextChanged(s: android.text.Editable?) = render()
        })
        content.addView(search, LinearLayout.LayoutParams(MATCH, WRAP).apply { topMargin = dp(4) })
        list.orientation = LinearLayout.VERTICAL
        content.addView(list)
        val clear = context.label(L("清除"), 17f, Color.rgb(255, 69, 58))
        clear.gravity = Gravity.CENTER
        clear.setPadding(dp(16), 0, dp(4), 0)
        clear.setOnClickListener { confirmClear() }
        trailing.addView(clear, 0, LinearLayout.LayoutParams(WRAP, MATCH))
        render()
    }

    private fun confirmClear() {
        val options = arrayOf(L("最近一小时"), L("今天"), L("全部"))
        AlertDialog.Builder(context).setTitle(L("清除历史记录")).setItems(options) { _, which ->
            val since = when (which) {
                0 -> System.currentTimeMillis() - 3600_000
                1 -> Calendar.getInstance().apply { set(Calendar.HOUR_OF_DAY, 0); set(Calendar.MINUTE, 0); set(Calendar.SECOND, 0) }.timeInMillis
                else -> 0L
            }
            HistoryStore.clear(since)
            render()
        }.show()
    }

    private fun render() {
        list.removeAllViews()
        HistoryStore.ensureLoaded()
        val q = search.text.toString().trim().lowercase()
        val entries = HistoryStore.entries.filter { q.isEmpty() || it.title.lowercase().contains(q) || it.url.lowercase().contains(q) }.take(500)
        if (entries.isEmpty()) {
            list.addView(footer(L("没有历史记录")).apply { gravity = Gravity.CENTER; setPadding(0, dp(60), 0, 0) }, LinearLayout.LayoutParams(MATCH, WRAP))
            return
        }
        // 按天分组
        var currentDay = ""
        var rows = mutableListOf<View>()
        fun flush() {
            if (rows.isEmpty()) return
            list.addView(sectionHeader(currentDay))
            list.addView(group(*rows.toTypedArray()))
            rows = mutableListOf()
        }
        for (e in entries) {
            val day = when {
                DateUtils.isToday(e.time) -> L("今天")
                DateUtils.isToday(e.time + DateUtils.DAY_IN_MILLIS) -> L("昨天")
                else -> DateUtils.formatDateTime(context, e.time, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_WEEKDAY)
            }
            if (day != currentDay) { flush(); currentDay = day }
            val row = row(e.title.ifBlank { displayHost(e.url) ?: e.url }, displayHost(e.url), icon = FaviconStore.get(e.url), iconRes = R.drawable.ic_globe) { onOpen?.invoke(e.url) }
            row.setOnLongClickListener {
                HistoryStore.remove(setOf(e.id)); render(); true
            }
            rows.add(row)
        }
        flush()
    }
}

// MARK: - 设置

@SuppressLint("ViewConstructor")
class SettingsPanel(context: Context, insets: () -> Pair<Int, Int>) : SheetPanel(context, L("设置"), insets = insets) {
    var onProfiles: (() -> Unit)? = null
    var onClearData: (() -> Unit)? = null
    var onSetDefaultBrowser: (() -> Unit)? = null

    init { render() }

    fun render() {
        content.removeAllViews()
        val p = ProfileStore.current
        content.addView(group(row(L("个人资料"), icon = Avatars.bitmap(p, dp(24)), value = p.name) { onProfiles?.invoke() }))

        content.addView(sectionHeader(L("搜索")))
        content.addView(group(row(L("搜索引擎"), value = Prefs.searchEngine.displayName) {
            val engines = SearchEngine.entries
            AlertDialog.Builder(context).setTitle(L("搜索引擎"))
                .setSingleChoiceItems(engines.map { it.displayName }.toTypedArray(), engines.indexOf(Prefs.searchEngine)) { d, i ->
                    Prefs.searchEngine = engines[i]; d.dismiss(); render()
                }.show()
        }))

        content.addView(sectionHeader(L("视频播放")))
        val video = mutableListOf<View>()
        if (!context.isTablet) video.add(toggle(L("全屏时自动横屏"), checked = Prefs.autoRotate) { Prefs.autoRotate = it })
        video.add(toggle(L("离开 App 时自动画中画"), checked = Prefs.autoPiP) { Prefs.autoPiP = it })
        video.add(toggle(L("控件隐藏时保留细进度条"), checked = Prefs.alwaysShowProgress) { Prefs.alwaysShowProgress = it })
        video.add(row(L("控制按钮位置"), value = if (Prefs.railSide == Side.LEFT) L("左侧") else L("右侧")) {
            Prefs.railSide = if (Prefs.railSide == Side.LEFT) Side.RIGHT else Side.LEFT; render()
        })
        content.addView(group(*video.toTypedArray()))
        content.addView(footer(L("全屏播放时也可以直接拖动按钮列换到另一侧。")))

        val blocked = Prefs.strings("appLinksBlocked")
        content.addView(sectionHeader(""))
        content.addView(group(row(L("禁止跳转 App"), value = if (blocked.isEmpty()) L("无") else L("%d 个网站", blocked.size)) { editHosts("appLinksBlocked", L("禁止跳转 App")) }))
        content.addView(footer(L("在工具栏菜单里选“在此网站禁止跳转 App”，该网站的链接就只在浏览器里打开，不会跳到 YouTube 等 App。")))

        content.addView(sectionHeader(L("默认浏览器")))
        content.addView(group(row(L("设为默认浏览器")) { onSetDefaultBrowser?.invoke() }))

        content.addView(sectionHeader(L("隐私")))
        content.addView(group(row(L("清除浏览数据"), titleColor = Color.rgb(255, 69, 58)) {
            AlertDialog.Builder(context).setMessage(L("清除所有网站的 Cookie、缓存、本地存储和历史记录？"))
                .setPositiveButton(L("清除")) { _, _ -> onClearData?.invoke() }
                .setNegativeButton(L("取消"), null).show()
        }))
        if (!WebProfiles.supported) content.addView(footer(L("这台设备的 WebView 版本较旧，不支持独立的个人资料和无痕数据。更新“Android System WebView”后即可使用。")))

        val version = runCatching { context.packageManager.getPackageInfo(context.packageName, 0).versionName }.getOrNull() ?: ""
        content.addView(sectionHeader(""))
        content.addView(group(row(L("版本"), value = version)))
    }

    private fun editHosts(key: String, title: String) {
        val hosts = Prefs.strings(key).sorted()
        if (hosts.isEmpty()) {
            AlertDialog.Builder(context).setTitle(title).setMessage(L("没有网站")).setPositiveButton(L("好"), null).show()
            return
        }
        val checked = BooleanArray(hosts.size) { true }
        AlertDialog.Builder(context).setTitle(L("已禁止的网站（%d）", hosts.size))
            .setMultiChoiceItems(hosts.toTypedArray(), checked) { _, i, v -> checked[i] = v }
            .setPositiveButton(L("完成")) { _, _ ->
                Prefs.setStrings(key, hosts.filterIndexed { i, _ -> checked[i] }.toSet())
                render()
            }.show()
    }
}

// MARK: - 个人资料

@SuppressLint("ViewConstructor")
class ProfilesPanel(context: Context, insets: () -> Pair<Int, Int>) : SheetPanel(context, L("个人资料"), insets = insets) {
    var onSwitch: ((String) -> Unit)? = null

    init { render() }

    fun render() {
        content.removeAllViews()
        if (!WebProfiles.supported) content.addView(footer(L("这台设备的 WebView 版本较旧，不支持独立的个人资料和无痕数据。更新“Android System WebView”后即可使用。")))
        val rows = ProfileStore.profiles.map { p ->
            val current = p === ProfileStore.current
            val r = row(p.name, if (current) L("当前") else null, icon = Avatars.bitmap(p, dp(24)), accessory = if (current) context.icon(R.drawable.ic_check, Palette.tint, 20) else null) {
                if (!current) onSwitch?.invoke(p.id)
            }
            r.setOnLongClickListener { edit(p); true }
            r
        }
        content.addView(sectionHeader(""))
        content.addView(group(*rows.toTypedArray()))
        content.addView(footer(L("每个个人资料有独立的登录状态、Cookie、标签页、历史记录和收藏；广告过滤、翻译、下载等设置共用。长按可以改名或删除。")))
        content.addView(sectionHeader(""))
        content.addView(group(row(L("新建个人资料"), iconRes = R.drawable.ic_add_circle, titleColor = Palette.tint) { create() }))
    }

    fun create() {
        prompt(context, L("新建个人资料"), "", L("名字")) { name ->
            if (name.isBlank()) return@prompt
            val p = ProfileStore.add(name.trim(), ProfileStore.profiles.size)
            render()
            onSwitch?.invoke(p.id)
        }
    }

    private fun edit(p: Profile) {
        val options = mutableListOf(L("重命名"), L("换个颜色"))
        if (!p.isDefault && p !== ProfileStore.current) options.add(L("删除"))
        AlertDialog.Builder(context).setTitle(p.name).setItems(options.toTypedArray()) { _, i ->
            when (i) {
                0 -> prompt(context, L("重命名"), p.name, L("名字")) { name -> if (name.isNotBlank()) { p.name = name.trim(); ProfileStore.update(p); render() } }
                1 -> { p.avatar = (p.avatar + 1) % Avatars.colors.size; ProfileStore.update(p); render() }
                2 -> AlertDialog.Builder(context).setMessage(L("删除“%@”和它的全部网站数据、历史记录和收藏？", p.name))
                    .setPositiveButton(L("删除")) { _, _ -> ProfileStore.remove(p.id); render() }
                    .setNegativeButton(L("取消"), null).show()
            }
        }.show()
    }
}

fun prompt(context: Context, title: String, value: String, hint: String, onDone: (String) -> Unit) {
    val field = EditText(context)
    field.setText(value)
    field.hint = hint
    field.isSingleLine = true
    field.inputType = InputType.TYPE_CLASS_TEXT
    field.setSelection(field.text.length)
    val box = LinearLayout(context)
    box.setPadding(context.dp(20), context.dp(8), context.dp(20), 0)
    box.addView(field, LinearLayout.LayoutParams(MATCH, WRAP))
    AlertDialog.Builder(context).setTitle(title).setView(box)
        .setPositiveButton(L("好")) { _, _ -> onDone(field.text.toString()) }
        .setNegativeButton(L("取消"), null).show()
    field.requestFocus()
}

// MARK: - 下载

/** 下载交给系统 DownloadManager（后台继续、通知栏有进度），文件放在 下载/Aether */
object Downloads {
    private val manager get() = AetherApp.app.getSystemService(DownloadManager::class.java)

    fun start(url: String, userAgent: String?, contentDisposition: String?, mime: String?, referer: String?): String? {
        if (!url.startsWith("http")) return null
        val name = URLUtil.guessFileName(url, contentDisposition, mime)
        val req = DownloadManager.Request(Uri.parse(url))
        CookieManager.getInstance().getCookie(url)?.let { req.addRequestHeader("Cookie", it) }
        userAgent?.let { req.addRequestHeader("User-Agent", it) }
        referer?.let { req.addRequestHeader("Referer", it) }
        mime?.let { req.setMimeType(it) }
        req.setTitle(name)
        req.setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
        req.setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS, "Aether/$name")
        val id = runCatching { manager.enqueue(req) }.getOrNull() ?: return null
        val ids = Prefs.strings("downloads")
        ids.add(id.toString())
        Prefs.setStrings("downloads", ids)
        return name
    }

    data class Item(val id: Long, val title: String, val status: Int, val done: Long, val total: Long, val time: Long)

    fun items(): List<Item> {
        val ids = Prefs.strings("downloads").mapNotNull { it.toLongOrNull() }
        if (ids.isEmpty()) return emptyList()
        val out = mutableListOf<Item>()
        manager.query(DownloadManager.Query().setFilterById(*ids.toLongArray()))?.use { c ->
            while (c.moveToNext()) {
                out.add(Item(
                    c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_ID)),
                    c.getString(c.getColumnIndexOrThrow(DownloadManager.COLUMN_TITLE)) ?: "",
                    c.getInt(c.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)),
                    c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR)),
                    c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES)),
                    c.getLong(c.getColumnIndexOrThrow(DownloadManager.COLUMN_LAST_MODIFIED_TIMESTAMP)),
                ))
            }
        }
        return out.sortedByDescending { it.time }
    }

    val activeCount: Int get() = items().count { it.status == DownloadManager.STATUS_RUNNING || it.status == DownloadManager.STATUS_PENDING }

    fun open(context: Context, item: Item) {
        val uri = manager.getUriForDownloadedFile(item.id) ?: return
        val intent = Intent(Intent.ACTION_VIEW).setDataAndType(uri, manager.getMimeTypeForDownloadedFile(item.id))
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        runCatching { context.startActivity(Intent.createChooser(intent, item.title).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
    }

    fun remove(item: Item, deleteFile: Boolean) {
        if (deleteFile) manager.remove(item.id)
        Prefs.setStrings("downloads", Prefs.strings("downloads").apply { remove(item.id.toString()) })
    }
}

@SuppressLint("ViewConstructor")
class DownloadsPanel(context: Context, insets: () -> Pair<Int, Int>) : SheetPanel(context, L("下载"), insets = insets) {
    private val refresh = object : Runnable {
        override fun run() { render(); if (isAttachedToWindow) postDelayed(this, 1000) }
    }

    override fun onAttachedToWindow() { super.onAttachedToWindow(); post(refresh) }
    override fun onDetachedFromWindow() { super.onDetachedFromWindow(); removeCallbacks(refresh) }

    private fun render() {
        content.removeAllViews()
        val items = Downloads.items()
        if (items.isEmpty()) {
            content.addView(footer(L("没有下载")).apply { gravity = Gravity.CENTER; setPadding(0, dp(80), 0, 0) }, LinearLayout.LayoutParams(MATCH, WRAP))
            return
        }
        val rows = items.map { item ->
            val status = when (item.status) {
                DownloadManager.STATUS_SUCCESSFUL -> android.text.format.Formatter.formatShortFileSize(context, item.total)
                DownloadManager.STATUS_FAILED -> L("下载失败")
                DownloadManager.STATUS_PAUSED -> L("已暂停")
                else -> if (item.total > 0) "${android.text.format.Formatter.formatShortFileSize(context, item.done)} / ${android.text.format.Formatter.formatShortFileSize(context, item.total)}" else L("正在下载…")
            }
            val r = row(item.title, status, iconRes = R.drawable.ic_file) { if (item.status == DownloadManager.STATUS_SUCCESSFUL) Downloads.open(context, item) }
            r.setOnLongClickListener {
                AlertDialog.Builder(context).setTitle(item.title).setItems(arrayOf(L("从列表中移除"), L("删除文件"))) { _, i ->
                    Downloads.remove(item, i == 1); render()
                }.show()
                true
            }
            r
        }
        content.addView(sectionHeader(""))
        content.addView(group(*rows.toTypedArray()))
        content.addView(footer(L("文件保存在“下载/Aether”文件夹。")))
    }
}

fun TextView.centered(): TextView { gravity = Gravity.CENTER; return this }
