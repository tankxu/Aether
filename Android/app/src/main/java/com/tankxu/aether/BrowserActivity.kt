package com.tankxu.aether

import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.app.PictureInPictureParams
import android.app.role.RoleManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Message
import android.provider.Settings
import android.util.Rational
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.ValueCallback
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.webkit.JavaScriptReplyProxy
import org.json.JSONObject
import kotlin.math.max
import kotlin.math.min

class BrowserActivity : Activity(), TabManager.Listener {
    private lateinit var root: FrameLayout
    private val statusBackdrop by lazy { View(this) }
    private val webContainer by lazy { FrameLayout(this) }
    private val startView by lazy { StartView(this) }
    private val loadingBar by lazy { LoadingBarView(this) }
    private val handle by lazy { EdgeHandleView(this) }
    private val toolbar by lazy { BottomToolbarView(this) }
    private val toast by lazy { ToastView(this) }
    private lateinit var tabs: TabManager

    private var safeTop = 0
    private var safeBottom = 0
    private var safeLeft = 0
    private var safeRight = 0
    private var imeBottom = 0
    private var toolbarExpanded = false
    private var addressInput: AddressInputView? = null
    private var suggestions: SuggestionsView? = null
    private var findBar: View? = null
    private val panels = mutableListOf<View>()
    private var tabsPanel: TabsPanel? = null
    private var customView: View? = null
    private var customViewCallback: WebChromeClient.CustomViewCallback? = null
    private var fileCallback: ValueCallback<Array<Uri>>? = null
    private var lastTouchX = 0f
    private var lastTouchY = 0f
    private val main = Handler(Looper.getMainLooper())

    private val current: Tab? get() = tabs.current

    // MARK: - 生命周期

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        window.attributes = window.attributes.apply {
            layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
        root = object : FrameLayout(this) {
            override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
                super.onLayout(changed, l, t, r, b)
                layoutChrome()
            }
        }
        setContentView(root)
        tabs = TabManager(this)
        setUpViews()
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            safeTop = bars.top; safeBottom = bars.bottom; safeLeft = bars.left; safeRight = bars.right
            imeBottom = insets.getInsets(WindowInsetsCompat.Type.ime()).bottom
            startView.insetTop = safeTop
            startView.insetBottom = safeBottom
            player?.overlay?.insets = android.graphics.Rect(safeLeft, safeTop, safeRight, safeBottom)
            root.requestLayout()
            insets
        }

        tabs.restore()
        val incoming = intent?.let { urlFrom(it) }
        if (incoming != null) tabs.open(incoming, incognito = false)
        if (current == null) openNewTab(incognito = false, focusAddress = false)
        // 启动时如果停在网页上，先把工具栏展开；用户在页面上滑动或点一下再收起
        if (current?.isBlank == false) root.post { setToolbar(true) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        urlFrom(intent)?.let { url ->
            if (player != null) exitPlayer(true)
            tabs.open(url, incognito = false)
        }
    }

    private fun urlFrom(intent: Intent): String? = when (intent.action) {
        Intent.ACTION_VIEW -> intent.dataString
        Intent.ACTION_WEB_SEARCH -> intent.getStringExtra("query")?.let { URLResolver.resolve(it) }
        else -> null
    }

    override fun onStart() {
        super.onStart()
        current?.webView?.onResume()
        if (current?.isBlank != false) startView.space.onResume()
    }

    override fun onStop() {
        super.onStop()
        tabs.save()
        if (!isInPictureInPictureMode) {
            current?.webView?.onPause()
            startView.space.onPause()
        }
    }

    override fun onDestroy() {
        tabs.tabs.forEach { it.webView?.destroy() }
        super.onDestroy()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        updateChrome()
    }

    private fun setUpViews() {
        root.setBackgroundColor(Palette.background(isDarkMode))
        root.addView(statusBackdrop)
        root.addView(webContainer)
        root.addView(startView)
        root.addView(loadingBar)
        root.addView(handle)
        root.addView(toolbar)
        root.addView(toast, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        statusBackdrop.setBackgroundColor(Color.BLACK)

        startView.onSearch = { showAddressInput() }
        startView.onModeChange = { switchStartMode(it) }
        startView.onHistory = { showHistory() }
        startView.onCreateApp = { load("https://aether.poplab.ai/") }
        startView.onOpen = { load(it) }
        startView.onProfileMenu = { showProfileMenu(it) }
        startView.onAppMenu = { v, app -> showAppMenu(v, app) }

        toolbar.onBack = {
            val wv = current?.webView
            if (wv != null && wv.canGoBack()) wv.goBack() else toolbar.haptic()
        }
        toolbar.onBackLong = { showBackHistory(it) }
        toolbar.onAddress = { showAddressInput() }
        toolbar.onHome = { goHome() }
        toolbar.onNewTab = { openNewTab(current?.isIncognito ?: false, focusAddress = true) }
        toolbar.onReload = {
            current?.webView?.let { if (current?.isLoading == true) it.stopLoading() else it.reload() }
        }
        toolbar.onTabs = { showTabs() }
        toolbar.onSwitchTab = { switchTab(it) }
        toolbar.onCollapse = { setToolbar(false) }
        toolbar.onMore = { showMainMenu(it) }

        // 竖线是工具栏的开关：点一下展开，再点一下收起
        handle.onTap = { setToolbar(!toolbarExpanded) }
        handle.onDrop = { side, y -> handleDropped(side, y) }
        setToolbar(false, animated = false)
    }

    // MARK: - 布局

    private fun layoutChrome() {
        val w = root.width
        val h = root.height
        if (w == 0) return
        val inPlayer = player != null
        // 状态栏底色：采样网页顶部的颜色
        statusBackdrop.layout(0, 0, w, safeTop)
        // 三键导航时网页不伸到按钮下面；手势导航时铺到底（和 iOS 一样）
        val navButtons = safeBottom > dp(30)
        val webTop = if (inPlayer) 0 else safeTop
        val webBottom = if (inPlayer || !navButtons) h else h - safeBottom
        webContainer.layout(0, webTop, w, webBottom)
        startView.layout(0, 0, w, h)
        loadingBar.layout(0, webTop, w, webTop + dp(2))

        // 工具栏：竖屏居中，横屏靠竖线一侧
        val landscape = w > h
        val maxW = dp(if (landscape) 400 else 560)
        val tw = min(w - safeLeft - safeRight - dp(32), maxW)
        val th = dp(BottomToolbarView.TOTAL)
        val bottom = min(h - safeBottom - dp(2), h - dp(10))
        val tx = when {
            !landscape -> safeLeft + (w - safeLeft - safeRight - tw) / 2
            Prefs.handleSide == Side.RIGHT -> w - safeRight - dp(16) - tw
            else -> safeLeft + dp(16)
        }
        toolbar.measure(View.MeasureSpec.makeMeasureSpec(tw, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(th, View.MeasureSpec.EXACTLY))
        toolbar.layout(tx, bottom - th, tx + tw, bottom)
        layoutHandle()

        toast.measure(View.MeasureSpec.makeMeasureSpec(w - dp(48), View.MeasureSpec.AT_MOST), View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
        val toastY = h - safeBottom - dp(BottomToolbarView.B) - dp(64)
        toast.layout((w - toast.measuredWidth) / 2, toastY, (w + toast.measuredWidth) / 2, toastY + toast.measuredHeight)

        // 地址输入：键盘上方
        addressInput?.let { input ->
            val iw = min(w - safeLeft - safeRight - dp(32), dp(620))
            input.measure(View.MeasureSpec.makeMeasureSpec(iw, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(dp(48), View.MeasureSpec.EXACTLY))
            val iy = h - max(imeBottom, safeBottom) - dp(8) - dp(48)
            val ix = (w - iw) / 2
            input.layout(ix, iy, ix + iw, iy + dp(48))
            suggestions?.let { s ->
                s.measure(View.MeasureSpec.makeMeasureSpec(iw, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(iy - safeTop - dp(20), View.MeasureSpec.AT_MOST))
                s.layout(ix, iy - dp(10) - s.measuredHeight, ix + iw, iy - dp(10))
            }
        }
        findBar?.let { bar ->
            val bw = min(w - dp(32), dp(560))
            bar.measure(View.MeasureSpec.makeMeasureSpec(bw, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(dp(48), View.MeasureSpec.EXACTLY))
            val by = h - max(imeBottom, safeBottom) - dp(8) - dp(48)
            bar.layout((w - bw) / 2, by, (w + bw) / 2, by + dp(48))
        }
    }

    private fun layoutHandle() {
        if (handle.isDragging) return
        val w = root.width
        val h = root.height
        val hw = dp(EdgeHandleView.W)
        val hh = dp(EdgeHandleView.H)
        val guideTop = safeTop
        val guideH = h - safeTop - safeBottom
        val minY = guideTop + hh / 2
        val maxY = guideTop + guideH - hh / 2 - dp(8)
        val y = (guideTop + guideH * Prefs.handleY).toInt().coerceIn(minY, max(minY, maxY))
        handle.side = Prefs.handleSide
        toolbar.side = Prefs.handleSide
        val x = if (Prefs.handleSide == Side.LEFT) 0 else w - hw
        handle.measure(View.MeasureSpec.makeMeasureSpec(hw, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(hh, View.MeasureSpec.EXACTLY))
        handle.layout(x, y - hh / 2, x + hw, y + hh / 2)
        handle.translationX = 0f; handle.translationY = 0f
        handle.x = x.toFloat(); handle.y = (y - hh / 2).toFloat()
        // 首页的两颗按钮跟着竖线的高度
        toolbar.homeAnchorY = (y - toolbar.top).toFloat()
    }

    private fun handleDropped(side: Side, y: Float) {
        val guideH = root.height - safeTop - safeBottom
        Prefs.handleSide = side
        Prefs.handleY = if (guideH > 0) ((y - safeTop) / guideH).coerceIn(0f, 1f) else 0.72f
        val targetX = if (side == Side.LEFT) 0f else (root.width - handle.width).toFloat()
        handle.animate().x(targetX).setDuration(250).withEndAction { root.requestLayout() }.start()
        root.requestLayout()
    }

    // MARK: - 工具栏与竖线

    private fun setToolbar(expanded: Boolean, animated: Boolean = true) {
        toolbarExpanded = expanded
        toolbar.isEnabled = expanded
        if (expanded) updateChrome()
        val alpha = if (expanded) 1f else 0f
        val ty = if (expanded) 0f else dp(24f)
        val s = if (expanded) 1f else 0.96f
        toolbar.visibility = View.VISIBLE
        if (animated) {
            toolbar.animate().alpha(alpha).translationY(ty).scaleX(s).scaleY(s).setDuration(320)
                .setInterpolator(android.view.animation.OvershootInterpolator(0.8f))
                .withEndAction { if (!toolbarExpanded) toolbar.visibility = View.INVISIBLE }.start()
        } else {
            toolbar.alpha = alpha; toolbar.translationY = ty; toolbar.scaleX = s; toolbar.scaleY = s
            if (!expanded) toolbar.visibility = View.INVISIBLE
        }
    }

    private fun updateChrome() {
        val tab = current
        val incognito = tab?.isIncognito ?: false
        toolbar.update(tab)
        handle.incognito = incognito || (tab?.isBlank ?: true)
        val showStart = (tab?.isBlank ?: true) && player == null
        if (showStart != (startView.visibility == View.VISIBLE)) {
            startView.visibility = if (showStart) View.VISIBLE else View.GONE
            if (showStart) startView.reset()
        }
        startView.setIncognitoIfChanged(incognito)
        loadingBar.set(tab?.progress ?: 100, tab?.isLoading ?: false)
        val color = if (tab != null && !tab.isBlank) tab.chromeColor ?: Palette.background(isDarkMode || incognito) else Color.BLACK
        statusBackdrop.setBackgroundColor(color)
        root.setBackgroundColor(if (incognito) Color.BLACK else Palette.background(isDarkMode))
        val controller = WindowInsetsControllerCompat(window, root)
        val darkTop = if (showStart) true else isDarkColor(color)
        controller.isAppearanceLightStatusBars = !darkTop
        controller.isAppearanceLightNavigationBars = !(showStart || isDarkMode || incognito)
    }

    /** ⋯ 菜单。菜单从按钮往上展开，数组里越靠前越靠下（离手指越近） */
    private fun showMainMenu(anchor: View) {
        val tab = current ?: return
        val webView = tab.webView
        val isPage = !tab.isBlank && tab.url != null
        val groups = mutableListOf<MenuGroup>()
        val dark = tab.isIncognito || tab.isBlank || isDarkMode

        // 最下面一排：分享、查找、所有标签页
        val count = tabs.tabs(tab.isIncognito).count { !it.isBlank }
        val quick = mutableListOf<MenuElement>()
        if (isPage) {
            quick.add(MenuAction(L("分享"), R.drawable.ic_share) { share(tab.url!!, tab.title) })
            quick.add(MenuAction(L("查找"), R.drawable.ic_find) { setToolbar(false); showFindBar() })
        }
        quick.add(MenuAction(L("标签页（%d）", count), R.drawable.ic_tabs) { showTabs() })
        groups.add(MenuGroup(quick, compact = true))

        // 第二排：新建标签页、新建无痕标签页、历史记录
        groups.add(MenuGroup(listOf(
            MenuAction(L("新建标签页"), R.drawable.ic_add) { openNewTab(false, focusAddress = true) },
            MenuAction(L("无痕标签页"), R.drawable.ic_incognito) { openNewTab(true, focusAddress = true) },
            MenuAction(L("历史记录"), R.drawable.ic_history) { showHistory() },
        ), compact = true))

        // 当前页面的操作
        val pageItems = mutableListOf<MenuElement>()
        if (webView?.canGoForward() == true) pageItems.add(MenuAction(L("前进"), R.drawable.ic_forward) { webView.goForward() })
        if (tab.isFileDocument && tab.url?.startsWith("http") == true) {
            pageItems.add(MenuAction(L("下载此文件"), R.drawable.ic_download) {
                setToolbar(false)
                startDownload(tab.url!!, webView?.settings?.userAgentString, null, null)
            })
        }
        if (isPage) {
            val url = tab.url!!
            val saved = AppLibrary.contains(url)
            pageItems.add(MenuAction(if (saved) L("已添加到收藏") else L("添加到收藏"), if (saved) R.drawable.ic_star_fill else R.drawable.ic_star) {
                if (saved) {
                    AppLibrary.remove(url)
                    showToast(L("已从收藏中移除"))
                } else {
                    AppLibrary.add(tab.title, url)
                    showToast(L("已添加到收藏，在首页往左滑查看"))
                }
            })
            displayHost(url)?.let { pageItems.add(siteMenu(tab, it)) }
        }
        if (pageItems.isNotEmpty()) groups.add(MenuGroup(pageItems))

        // 最上面：下载、设置
        val active = Downloads.activeCount
        groups.add(MenuGroup(listOf(
            MenuAction(L("下载"), R.drawable.ic_download, subtitle = if (active > 0) L("%d 个正在下载", active) else null) { showDownloads() },
            MenuAction(L("设置"), R.drawable.ic_settings) { showSettings() },
        )))
        GlassMenu.show(root, anchor, groups, upward = true, dark = dark)
    }

    /** 二级菜单：只对当前网站生效的开关 */
    private fun siteMenu(tab: Tab, host: String): SubMenu {
        val appLinksBlocked = AppLinkPolicy.isBlocked(host)
        val popupsBlocked = PopupPolicy.isBlocked(host)
        val summary = mutableListOf<String>()
        if (tab.prefersDesktop) summary.add(L("桌面版"))
        if (appLinksBlocked) summary.add(L("禁止跳转 App"))
        if (popupsBlocked) summary.add(L("禁止弹出新标签页"))
        return SubMenu(L("网站设置"), R.drawable.ic_globe, summary.joinToString(" · ").ifEmpty { null }, header = host) {
            listOf(MenuGroup(listOf(
                MenuAction(if (tab.prefersDesktop) L("请求移动版网站") else L("请求桌面版网站"), if (tab.prefersDesktop) R.drawable.ic_phone else R.drawable.ic_desktop) {
                    tab.prefersDesktop = !tab.prefersDesktop
                    tab.webView?.let { configure(it, tab); it.reload() }
                },
                MenuAction(L("在此网站禁止跳转 App"), R.drawable.ic_app_link, checked = appLinksBlocked) { AppLinkPolicy.setBlocked(host, !appLinksBlocked) },
                MenuAction(L("在此网站禁止弹出新标签页"), R.drawable.ic_popup, checked = popupsBlocked) { PopupPolicy.setBlocked(host, !popupsBlocked) },
            )))
        }
    }

    /** 长按后退按钮：后退历史 */
    private fun showBackHistory(anchor: View) {
        val wv = current?.webView ?: return
        val list = wv.copyBackForwardList()
        val items = (list.currentIndex - 1 downTo max(0, list.currentIndex - 15)).map { i ->
            val item = list.getItemAtIndex(i)
            MenuAction(item.title?.takeIf { it.isNotBlank() } ?: displayHost(item.url) ?: item.url, subtitle = displayHost(item.url)) {
                wv.goBackOrForward(i - list.currentIndex)
            }
        }
        if (items.isEmpty()) return
        anchor.haptic(true)
        GlassMenu.show(root, anchor, listOf(MenuGroup(items.reversed())), upward = true)
    }

    /** 在地址胶囊上左右滑：切到同模式的相邻标签页 */
    private fun switchTab(offset: Int) {
        val tab = current ?: return
        val list = tabs.tabs(tab.isIncognito)
        val i = list.indexOf(tab)
        val target = list.getOrNull(i + offset) ?: return
        toolbar.haptic()
        tabs.select(target)
    }

    // MARK: - 导航

    fun load(url: String) {
        val tab = current
        if (tab != null) {
            val wv = tabs.ensureWebView(tab)
            wv.loadUrl(url)
            tab.url = url
            updateChrome()
        } else tabs.open(url, incognito = false)
        setToolbar(false)
    }

    /** 首页底部切换标准/无痕：空白标签页换成另一种模式的空白标签页 */
    private fun switchStartMode(incognito: Boolean) {
        val tab = current ?: return
        if (!tab.isBlank || tab.isIncognito == incognito) return
        val existing = tabs.tabs(incognito).firstOrNull { it.isBlank }
        if (existing != null) tabs.select(existing) else tabs.open(null, incognito)
        tabs.close(tab)
    }

    /** 回到主页：复用同模式的空白标签页，没有才新建；当前网页留在原标签页 */
    private fun goHome() {
        setToolbar(false)
        val incognito = current?.isIncognito ?: false
        if (current?.isBlank == true) return
        val blank = tabs.tabs(incognito).firstOrNull { it.isBlank }
        if (blank != null) tabs.select(blank) else openNewTab(incognito, focusAddress = false)
    }

    private fun openNewTab(incognito: Boolean, focusAddress: Boolean) {
        // 已经有同模式的空白标签页就直接用
        val blank = tabs.tabs(incognito).firstOrNull { it.isBlank }
        if (blank != null) tabs.select(blank) else tabs.open(null, incognito)
        setToolbar(false)
        if (focusAddress) root.post { showAddressInput() }
    }

    private fun tabFor(webView: WebView): Tab? = tabs.tabs.firstOrNull { it.webView === webView }

    private fun showAddressInput() {
        if (addressInput != null || player != null) return
        setToolbar(false)
        val tab = current
        val dark = tab?.isIncognito ?: false || tab?.isBlank ?: true
        val input = AddressInputView(this)
        val sugg = SuggestionsView(this)
        input.setIncognito(dark)
        input.onTextChange = { sugg.update(it, tab?.isIncognito ?: false); root.requestLayout() }
        input.onCancel = { hideAddressInput() }
        input.onSubmit = { text -> URLResolver.resolve(text)?.let { hideAddressInput(); load(it) } }
        sugg.onPick = { hideAddressInput(); load(it) }
        // 点空白处收起
        val scrim = View(this)
        scrim.setBackgroundColor(if (dark) Color.argb(110, 0, 0, 0) else Color.argb(60, 0, 0, 0))
        scrim.setOnClickListener { hideAddressInput() }
        scrim.tag = "addressScrim"
        root.addView(scrim, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        root.addView(sugg)
        root.addView(input)
        addressInput = input
        suggestions = sugg
        startView.setSearchHidden(true)
        scrim.alpha = 0f
        scrim.animate().alpha(1f).setDuration(200).start()
        handle.animate().alpha(0f).setDuration(200).start()
        input.focus(if (tab != null && !tab.isBlank) tab.url ?: "" else "")
    }

    private fun hideAddressInput() {
        val input = addressInput ?: return
        input.dismissKeyboard()
        addressInput = null
        val sugg = suggestions
        suggestions = null
        startView.setSearchHidden(false)
        val scrim = (0 until root.childCount).map { root.getChildAt(it) }.firstOrNull { it.tag == "addressScrim" }
        for (v in listOfNotNull(input, sugg, scrim)) v.animate().alpha(0f).setDuration(180).withEndAction { root.removeView(v) }.start()
        handle.animate().alpha(1f).setDuration(200).start()
    }

    private fun showFindBar() {
        val wv = current?.webView ?: return
        val bar = AddressInputView(this)
        bar.field.hint = L("在页面中查找")
        bar.setIncognito(current?.isIncognito ?: false)
        bar.onTextChange = { wv.findAllAsync(it) }
        bar.onSubmit = { wv.findNext(true) }
        bar.onCancel = {
            wv.clearMatches()
            bar.dismissKeyboard()
            root.removeView(bar)
            findBar = null
        }
        findBar = bar
        root.addView(bar)
        bar.focus("")
    }

    private fun showToast(text: String) {
        toast.bringToFront()
        toast.show(text)
        root.requestLayout()
    }

    private fun share(url: String, title: String?) {
        val intent = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, url)
        title?.let { intent.putExtra(Intent.EXTRA_SUBJECT, it) }
        runCatching { startActivity(Intent.createChooser(intent, null)) }
    }

    // MARK: - 面板

    private fun insetsPair() = safeTop to safeBottom

    private fun present(panel: View) {
        hideAddressInput()
        setToolbar(false)
        panels.add(panel)
        root.slideIn(panel)
    }

    private fun dismissPanel(panel: View) {
        panels.remove(panel)
        if (panel === tabsPanel) tabsPanel = null
        root.slideOut(panel)
    }

    private fun showTabs() {
        if (player != null) exitPlayer(true)
        setToolbar(false)
        current?.let { captureSnapshot(it) }
        val panel = TabsPanel(this, tabs, current?.isIncognito ?: false, ::insetsPair)
        panel.onSelect = { tab -> tabs.select(tab); dismissPanel(panel) }
        panel.onNew = { incognito -> dismissPanel(panel); openNewTab(incognito, focusAddress = true) }
        panel.onClose = { tab -> tabs.close(tab) }
        panel.onCloseAll = { incognito ->
            AlertDialog.Builder(this).setMessage(if (incognito) L("关闭全部无痕标签页？") else L("关闭全部标签页？"))
                .setPositiveButton(L("全部关闭")) { _, _ -> tabs.closeAll(incognito); panel.render() }
                .setNegativeButton(L("取消"), null).show()
        }
        panel.onDone = {
            dismissPanel(panel)
            if (current == null) openNewTab(false, focusAddress = false)
        }
        panel.onProfileMenu = { showProfileMenu(it) }
        tabsPanel = panel
        present(panel)
    }

    private fun showHistory() {
        val panel = HistoryPanel(this, ::insetsPair)
        panel.onDone = { dismissPanel(panel) }
        panel.onOpen = { url -> dismissPanel(panel); load(url) }
        present(panel)
    }

    private fun showDownloads() {
        val panel = DownloadsPanel(this, ::insetsPair)
        panel.onDone = { dismissPanel(panel) }
        present(panel)
    }

    private fun showSettings() {
        val panel = SettingsPanel(this, ::insetsPair)
        panel.onDone = { dismissPanel(panel) }
        panel.onProfiles = { showProfiles(create = false) }
        panel.onSetDefaultBrowser = { requestDefaultBrowser() }
        panel.onClearData = { clearBrowsingData(); showToast(L("已清除")) }
        present(panel)
    }

    private fun showProfiles(create: Boolean) {
        val panel = ProfilesPanel(this, ::insetsPair)
        panel.onDone = { dismissPanel(panel) }
        panel.onSwitch = { id ->
            switchProfile(id, showHome = true)
            panels.toList().forEach { dismissPanel(it) }
        }
        present(panel)
        if (create) panel.create()
    }

    /** 首页左上角头像：切换个人资料、新建、管理 */
    private fun showProfileMenu(anchor: View) {
        val items = ProfileStore.profiles.map { p ->
            MenuAction(p.name, checked = p === ProfileStore.current) {
                if (p !== ProfileStore.current) {
                    switchProfile(p.id, showHome = tabsPanel == null)
                    tabsPanel?.render()
                }
            }
        }
        GlassMenu.show(root, anchor, listOf(
            MenuGroup(items),
            MenuGroup(listOf(
                MenuAction(L("新建个人资料"), R.drawable.ic_add_circle) { showProfiles(create = true) },
                MenuAction(L("管理个人资料"), R.drawable.ic_manage) { showProfiles(create = false) },
            )),
        ), upward = false, dark = true)
    }

    private fun showAppMenu(anchor: View, app: WebApp) {
        val i = AppLibrary.apps.indexOf(app)
        GlassMenu.show(root, anchor, listOf(MenuGroup(listOfNotNull(
            MenuAction(L("在新标签页打开"), R.drawable.ic_add) { tabs.open(app.url, incognito = false) },
            MenuAction(L("重命名"), R.drawable.ic_edit) { prompt(this, L("重命名"), app.title, L("名字")) { if (it.isNotBlank()) AppLibrary.rename(app, it.trim()) } },
            if (i > 0) MenuAction(L("往前移"), R.drawable.ic_chevron_left) { AppLibrary.move(i, i - 1) } else null,
            if (i < AppLibrary.apps.size - 1) MenuAction(L("往后移"), R.drawable.ic_chevron_right) { AppLibrary.move(i, i + 1) } else null,
            MenuAction(L("从收藏中移除"), R.drawable.ic_delete, destructive = true) { AppLibrary.removeApp(app) },
        ))), upward = false, dark = true)
    }

    /** 切换个人资料：存好当前的标签页，换成另一个个人资料的标签页、收藏和历史记录（无痕标签页不受影响） */
    private fun switchProfile(id: String, showHome: Boolean) {
        if (id == ProfileStore.current.id) return
        if (player != null) exitPlayer(true)
        val keepIncognito = current?.isIncognito == true
        tabs.unloadNormalTabs()
        ProfileStore.setCurrent(id)
        HistoryStore.ensureLoaded()
        AppLibrary.ensureLoaded()
        AppLibrary.listeners.forEach { it() }
        tabs.restore()
        if (showHome || (current == null && !keepIncognito)) {
            val blank = tabs.tabs(false).firstOrNull { it.isBlank }
            if (blank != null) tabs.select(blank) else tabs.open(null, incognito = false)
        } else if (keepIncognito) tabs.tabs(true).lastOrNull()?.let { tabs.select(it) }
        startView.updateProfile()
        updateChrome()
        showToast(L("已切换到“%@”", ProfileStore.current.name))
    }

    private fun clearBrowsingData() {
        HistoryStore.clear()
        val profile = if (WebProfiles.supported) runCatching { androidx.webkit.ProfileStore.getInstance().getProfile(ProfileStore.current.webProfileName) }.getOrNull() else null
        if (profile != null) {
            profile.cookieManager.removeAllCookies(null)
            profile.webStorage.deleteAllData()
        } else {
            android.webkit.CookieManager.getInstance().removeAllCookies(null)
            android.webkit.WebStorage.getInstance().deleteAllData()
        }
        tabs.tabs.forEach { it.webView?.clearCache(true) }
    }

    private fun requestDefaultBrowser() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val rm = getSystemService(RoleManager::class.java)
            if (rm.isRoleAvailable(RoleManager.ROLE_BROWSER) && !rm.isRoleHeld(RoleManager.ROLE_BROWSER)) {
                runCatching { startActivityForResult(rm.createRequestRoleIntent(RoleManager.ROLE_BROWSER), 2) }
                return
            }
        }
        runCatching { startActivity(Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS)) }
    }

    // MARK: - 标签页

    override fun createWebView(tab: Tab): WebView {
        val wv = WebView(this)
        WebProfiles.apply(wv, if (tab.isIncognito) WebProfiles.INCOGNITO else ProfileStore.current.webProfileName)
        configure(wv, tab)
        WebBridge.install(wv) { handleBridge(it) }
        wv.webViewClient = Client()
        wv.webChromeClient = ChromeClient()
        wv.setBackgroundColor(Palette.background(isDarkMode))
        wv.setDownloadListener { url, ua, disposition, mime, _ ->
            if (url.startsWith("blob:") || url.startsWith("data:")) { showToast(L("这种文件暂时不能下载")); return@setDownloadListener }
            startDownload(url, ua, disposition, mime)
        }
        wv.setOnLongClickListener { showContextMenu(wv) }
        return wv
    }

    override fun onTabSelected(tab: Tab?, previous: Tab?) {
        previous?.let { if (it !== tab) captureSnapshot(it) }
        webContainer.removeAllViews()
        tab?.webView?.let { wv ->
            (wv.parent as? ViewGroup)?.removeView(wv)
            webContainer.addView(wv, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            wv.onResume()
        }
        previous?.webView?.let { if (previous !== tab) it.onPause() }
        hideAddressInput()
        updateChrome()
    }

    override fun onTabsChanged() {
        updateChrome()
    }

    /** 标签页总览用的截图 */
    private fun captureSnapshot(tab: Tab) {
        val wv = tab.webView ?: return
        if (tab.isBlank || wv.width == 0 || wv.height == 0) return
        val scale = 0.4f
        val bmp = Bitmap.createBitmap((wv.width * scale).toInt(), (wv.height * scale).toInt(), Bitmap.Config.RGB_565)
        val c = Canvas(bmp)
        c.scale(scale, scale)
        c.translate(-wv.scrollX.toFloat(), -wv.scrollY.toFloat())
        runCatching { wv.draw(c) }
        tab.snapshot = bmp
    }

    // MARK: - 页面上的点击（收起工具栏）

    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        if (ev.actionMasked == MotionEvent.ACTION_DOWN) {
            lastTouchX = ev.x; lastTouchY = ev.y
            if (toolbarExpanded && panels.isEmpty() && addressInput == null && current?.isBlank == false) {
                val overToolbar = hit(toolbar, ev) && toolbarChildHit(ev)
                val overHandle = hit(handle, ev)
                val menuOpen = root.getChildAt(root.childCount - 1).let { it !== toolbar && it !== toast && it is FrameLayout && it.childCount == 1 && it !is StartView && it !== webContainer }
                if (!overToolbar && !overHandle && !menuOpen) setToolbar(false)
            }
        }
        return super.dispatchTouchEvent(ev)
    }

    private fun hit(v: View, ev: MotionEvent): Boolean {
        val loc = IntArray(2); v.getLocationOnScreen(loc)
        return ev.rawX >= loc[0] && ev.rawX <= loc[0] + v.width && ev.rawY >= loc[1] && ev.rawY <= loc[1] + v.height
    }

    private fun toolbarChildHit(ev: MotionEvent): Boolean =
        (0 until toolbar.childCount).map { toolbar.getChildAt(it) }.any { it.visibility == View.VISIBLE && hit(it, ev) }

    // MARK: - 长按链接

    private fun showContextMenu(wv: WebView): Boolean {
        val r = wv.hitTestResult
        val type = r.type
        if (type != WebView.HitTestResult.SRC_ANCHOR_TYPE && type != WebView.HitTestResult.SRC_IMAGE_ANCHOR_TYPE && type != WebView.HitTestResult.IMAGE_TYPE) return false
        val extra = r.extra ?: return false
        if (type == WebView.HitTestResult.SRC_IMAGE_ANCHOR_TYPE) {
            // 图片链接：extra 是图片地址，链接地址要另外问
            val msg = Handler(Looper.getMainLooper()) { m ->
                val href = m.data.getString("url")?.takeIf { it.isNotEmpty() } ?: extra
                linkMenu(href, extra)
                true
            }.obtainMessage()
            wv.requestFocusNodeHref(msg)
        } else if (type == WebView.HitTestResult.IMAGE_TYPE) linkMenu(null, extra) else linkMenu(extra, null)
        return true
    }

    private fun linkMenu(href: String?, image: String?) {
        val anchor = View(this)
        root.addView(anchor, FrameLayout.LayoutParams(1, 1))
        anchor.x = lastTouchX; anchor.y = lastTouchY
        root.haptic(true)
        val items = mutableListOf<MenuElement>()
        val incognito = current?.isIncognito ?: false
        if (href != null) {
            items.add(MenuAction(L("在新标签页打开"), R.drawable.ic_add) { tabs.open(href, incognito, select = true, after = current) })
            items.add(MenuAction(L("在后台打开"), R.drawable.ic_open_bg) { tabs.open(href, incognito, select = false, after = current); showToast(L("已在后台打开")) })
            if (!incognito) items.add(MenuAction(L("在无痕标签页打开"), R.drawable.ic_incognito) { tabs.open(href, true) })
            items.add(MenuAction(L("拷贝链接"), R.drawable.ic_copy) { copy(href) })
            items.add(MenuAction(L("分享…"), R.drawable.ic_share) { share(href, null) })
            items.add(MenuAction(L("下载链接文件"), R.drawable.ic_download) { startDownload(href, current?.webView?.settings?.userAgentString, null, null) })
        }
        if (image != null) {
            items.add(MenuAction(L("在新标签页打开图片"), R.drawable.ic_add) { tabs.open(image, incognito, after = current) })
            items.add(MenuAction(L("存储图像"), R.drawable.ic_download) { startDownload(image, current?.webView?.settings?.userAgentString, null, null) })
            items.add(MenuAction(L("拷贝图片地址"), R.drawable.ic_copy) { copy(image) })
        }
        val header = href ?: image
        root.post {
            GlassMenu.show(root, anchor, listOf(MenuGroup(listOf(SubMenu(header ?: "", 0) { emptyList() }).take(0) + items)), upward = lastTouchY > root.height / 2)
            root.removeView(anchor)
        }
    }

    private fun copy(text: String) {
        getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("url", text))
        showToast(L("已拷贝"))
    }

    private fun startDownload(url: String, ua: String?, disposition: String?, mime: String?) {
        val name = Downloads.start(url, ua, disposition, mime, current?.url)
        showToast(if (name != null) L("开始下载“%@”", name) else L("这种文件暂时不能下载"))
    }

    // MARK: - 网页脚本消息

    private fun handleBridge(m: WebBridge.Message) {
        val tab = tabFor(m.webView) ?: return
        when (m.handler) {
            "aetherChrome" -> {
                if (!m.isMainFrame) return
                fun c(k: String) = m.body.optDouble(k, 255.0).toInt().coerceIn(0, 255)
                tab.chromeColor = Color.rgb(c("r"), c("g"), c("b"))
                if (m.body.optBoolean("pixels")) sampleTopPixels(tab)
                if (tab === current) updateChrome()
            }
            "aether" -> when (m.body.optString("type")) {
                "enter" -> enterPlayer(m.webView, m.reply, PlayerState.from(m.body))
                "state" -> player?.let { if (it.webView === m.webView) { it.reply = m.reply; it.overlay.update(PlayerState.from(m.body)); updatePiPParams() } }
                "exit" -> if (player?.webView === m.webView) exitPlayer(false)
            }
        }
    }

    /** 页面顶部露出的是背后的画布或渐变时，截下最顶上一条取平均色 */
    private fun sampleTopPixels(tab: Tab) {
        val url = tab.url
        main.postDelayed({
            val wv = tab.webView ?: return@postDelayed
            if (tab.url != url || wv.width == 0) return@postDelayed
            val bmp = Bitmap.createBitmap(32, 2, Bitmap.Config.ARGB_8888)
            val c = Canvas(bmp)
            c.scale(32f / wv.width, 1f)
            c.translate(-wv.scrollX.toFloat(), -wv.scrollY.toFloat())
            runCatching { wv.draw(c) }
            var r = 0L; var g = 0L; var b = 0L
            for (x in 0 until 32) for (y in 0 until 2) { val p = bmp.getPixel(x, y); r += Color.red(p); g += Color.green(p); b += Color.blue(p) }
            tab.chromeColor = Color.rgb((r / 64).toInt(), (g / 64).toInt(), (b / 64).toInt())
            if (tab === current) updateChrome()
        }, 500)
    }

    // MARK: - 全屏视频

    private class PlayerSession(val webView: WebView, var reply: JavaScriptReplyProxy, val overlay: PlayerOverlayView, val previousOrientation: Int) {
        var orientationDecided = false
    }

    private var player: PlayerSession? = null

    private fun enterPlayer(webView: WebView, reply: JavaScriptReplyProxy, state: PlayerState) {
        if (webView !== current?.webView || panels.isNotEmpty()) {
            WebBridge.call(reply, "__aether.cmd", PlayerCommand.Exit.payload)
            return
        }
        player?.let {
            it.reply = reply
            it.overlay.update(state)
            return
        }
        hideAddressInput()
        setToolbar(false, animated = false)
        val overlay = PlayerOverlayView(this, root)
        overlay.insets = android.graphics.Rect(safeLeft, safeTop, safeRight, safeBottom)
        overlay.onCommand = { sendPlayerCommand(it) }
        overlay.onExit = { exitPlayer(true) }
        overlay.onRotate = { rotatePlayer() }
        overlay.onPiP = { enterPiP() }
        overlay.onDismissDrag = { dy ->
            // 画面跟手往下走并略微缩小
            val s = 1 - min(dy / dp(1600f), 0.15f)
            webContainer.translationY = dy
            webContainer.scaleX = s; webContainer.scaleY = s
        }
        overlay.onDismissEnd = { commit ->
            if (commit) {
                webContainer.animate().translationY(webContainer.translationY + dp(260f)).alpha(0f).setDuration(220).withEndAction {
                    exitPlayer(true)
                    webContainer.translationY = 0f; webContainer.scaleX = 1f; webContainer.scaleY = 1f; webContainer.alpha = 1f
                }.start()
            } else webContainer.animate().translationY(0f).scaleX(1f).scaleY(1f).setDuration(250).start()
        }
        player = PlayerSession(webView, reply, overlay, requestedOrientation)
        root.addView(overlay, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        for (v in listOf(statusBackdrop, loadingBar, startView, toolbar, handle)) v.visibility = View.GONE
        root.setBackgroundColor(Color.BLACK)
        // 隐藏状态栏和导航栏，从边缘滑一下临时出现
        val controller = WindowInsetsControllerCompat(window, root)
        controller.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        controller.hide(WindowInsetsCompat.Type.systemBars())
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        overlay.update(state)
        root.requestLayout()
        decideOrientation(state)
        updatePiPParams()
    }

    private fun sendPlayerCommand(c: PlayerCommand) {
        val p = player ?: return
        WebBridge.call(p.reply, "__aether.cmd", c.payload)
    }

    /** 拿到视频尺寸后决定一次横竖屏；平板不强制转屏 */
    private fun decideOrientation(state: PlayerState) {
        val p = player ?: return
        if (p.orientationDecided || state.videoWidth <= 0 || state.videoHeight <= 0) return
        p.orientationDecided = true
        if (!Prefs.autoRotate || isTablet) return
        requestedOrientation = when {
            state.videoWidth > state.videoHeight * 1.05 -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            state.videoHeight > state.videoWidth -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
            else -> requestedOrientation
        }
    }

    private fun rotatePlayer() {
        val landscape = root.width > root.height
        requestedOrientation = if (landscape) ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
    }

    private fun exitPlayer(notifyPage: Boolean) {
        val p = player ?: return
        if (notifyPage) {
            sendPlayerCommand(PlayerCommand.Exit)
            // 嵌套 iframe 时父页面也铺满了承载它的 iframe，一并还原
            p.webView.evaluateJavascript("window.__aether && window.__aether.clear()", null)
        }
        player = null
        root.removeView(p.overlay)
        for (v in listOf(statusBackdrop, loadingBar, toolbar, handle)) v.visibility = View.VISIBLE
        toolbar.visibility = if (toolbarExpanded) View.VISIBLE else View.INVISIBLE
        WindowInsetsControllerCompat(window, root).show(WindowInsetsCompat.Type.systemBars())
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        requestedOrientation = p.previousOrientation
        webContainer.translationY = 0f; webContainer.scaleX = 1f; webContainer.scaleY = 1f; webContainer.alpha = 1f
        updatePiPParams()
        updateChrome()
        root.requestLayout()
    }

    // MARK: - 画中画

    private fun pipParams(): PictureInPictureParams {
        val b = PictureInPictureParams.Builder()
        val s = player?.overlay?.state
        if (s != null && s.videoWidth > 0 && s.videoHeight > 0) {
            val ratio = (s.videoWidth / s.videoHeight).coerceIn(1 / 2.39, 2.39)
            b.setAspectRatio(Rational((ratio * 1000).toInt(), 1000))
        }
        if (Build.VERSION.SDK_INT >= 31) {
            b.setAutoEnterEnabled(player != null && Prefs.autoPiP && player?.overlay?.isPlaying == true)
            b.setSeamlessResizeEnabled(true)
        }
        return b.build()
    }

    private fun updatePiPParams() {
        runCatching { setPictureInPictureParams(pipParams()) }
    }

    private fun enterPiP() {
        if (player == null) return
        runCatching { enterPictureInPictureMode(pipParams()) }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        // Android 12 以前没有自动进入，离开时手动进
        if (Build.VERSION.SDK_INT < 31 && player != null && Prefs.autoPiP && player?.overlay?.isPlaying == true) enterPiP()
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        player?.overlay?.setPictureInPicture(isInPictureInPictureMode)
    }

    // MARK: - 返回键

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        val top = root.getChildAt(root.childCount - 1)
        // 菜单
        if (top is FrameLayout && top.childCount == 1 && top !in panels && top !== webContainer && top !is StartView && top !is PlayerOverlayView && top !is BottomToolbarView) {
            val card = top.getChildAt(0)
            if (card != null && card.elevation >= dp(15f)) { GlassMenu.dismiss(top); return }
        }
        customView?.let { hideCustomView(); return }
        panels.lastOrNull()?.let { if (it === tabsPanel) { dismissPanel(it); if (current == null) openNewTab(false, false) } else dismissPanel(it); return }
        if (addressInput != null) { hideAddressInput(); return }
        findBar?.let { root.removeView(it); findBar = null; current?.webView?.clearMatches(); return }
        if (player != null) { exitPlayer(true); return }
        if (toolbarExpanded) { setToolbar(false); return }
        val tab = current
        val wv = tab?.webView
        if (wv != null && wv.canGoBack()) { wv.goBack(); return }
        if (tab != null && !tab.isBlank) { goHome(); return }
        moveTaskToBack(true)
    }

    // MARK: - 文件上传

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 1) {
            fileCallback?.onReceiveValue(WebChromeClient.FileChooserParams.parseResult(resultCode, data))
            fileCallback = null
        }
    }

    private fun hideCustomView() {
        val v = customView ?: return
        root.removeView(v)
        customView = null
        customViewCallback?.onCustomViewHidden()
        customViewCallback = null
        WindowInsetsControllerCompat(window, root).show(WindowInsetsCompat.Type.systemBars())
    }

    // MARK: - WebViewClient

    private inner class Client : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            val url = request.url
            val scheme = url.scheme?.lowercase() ?: return false
            if (scheme in setOf("http", "https", "about", "data", "blob", "javascript", "file")) return false
            // 其他 App 的链接（intent://、weixin:// …）
            val host = displayHost(view.url)
            val intent = runCatching {
                if (scheme == "intent") Intent.parseUri(url.toString(), Intent.URI_INTENT_SCHEME) else Intent(Intent.ACTION_VIEW, url)
            }.getOrNull() ?: return true
            intent.addCategory(Intent.CATEGORY_BROWSABLE)
            intent.component = null
            intent.selector = null
            val fallback = intent.getStringExtra("browser_fallback_url")
            if (AppLinkPolicy.isBlocked(host)) {
                fallback?.let { view.loadUrl(it) }
                return true
            }
            if (!request.hasGesture() && fallback != null) { view.loadUrl(fallback); return true }
            if (request.hasGesture()) confirmOpenExternal(intent, fallback, view)
            else fallback?.let { view.loadUrl(it) }
            return true
        }

        override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
            val tab = tabFor(view) ?: return
            tab.url = url
            tab.isLoading = true
            tab.chromeColor = null
            if (tab === current) updateChrome()
        }

        override fun onPageFinished(view: WebView, url: String?) {
            val tab = tabFor(view) ?: return
            tab.isLoading = false
            tab.url = view.url ?: url
            if (!tab.isIncognito && !tab.isBlank) HistoryStore.record(tab.url!!, view.title)
            if (tab === current) updateChrome()
            tabs.save()
        }

        override fun doUpdateVisitedHistory(view: WebView, url: String?, isReload: Boolean) {
            val tab = tabFor(view) ?: return
            tab.url = url
            if (!tab.isIncognito && !isReload && url != null && !tab.isBlank) HistoryStore.record(url, view.title)
            if (tab === current) updateChrome()
        }

        override fun onRenderProcessGone(view: WebView, detail: android.webkit.RenderProcessGoneDetail?): Boolean {
            // 网页进程崩了：换一个新的 WebView 重新打开
            val tab = tabFor(view) ?: return true
            if (player?.webView === view) exitPlayer(false)
            val url = tab.url
            (view.parent as? ViewGroup)?.removeView(view)
            view.destroy()
            tab.webView = null
            tab.pendingUrl = url
            if (tab === current) { tabs.ensureWebView(tab); onTabSelected(tab, null) }
            return true
        }
    }

    private fun confirmOpenExternal(intent: Intent, fallback: String?, view: WebView) {
        val info = packageManager.resolveActivity(intent, 0)
        if (info == null) { fallback?.let { view.loadUrl(it) }; return }
        val name = info.loadLabel(packageManager).toString()
        AlertDialog.Builder(this).setMessage(L("在“%@”中打开？", name))
            .setPositiveButton(L("打开")) { _, _ -> runCatching { startActivity(intent) } }
            .setNegativeButton(L("取消"), null).show()
    }

    // MARK: - WebChromeClient

    private inner class ChromeClient : WebChromeClient() {
        override fun onProgressChanged(view: WebView, newProgress: Int) {
            val tab = tabFor(view) ?: return
            tab.progress = newProgress
            if (tab === current) loadingBar.set(newProgress, tab.isLoading)
        }

        override fun onReceivedTitle(view: WebView, title: String?) {
            val tab = tabFor(view) ?: return
            tab.title = title ?: ""
            if (!tab.isIncognito) HistoryStore.updateTitle(view.url, title)
        }

        override fun onReceivedIcon(view: WebView, icon: Bitmap?) {
            if (icon != null) FaviconStore.put(view.url, icon)
        }

        override fun onCreateWindow(view: WebView, isDialog: Boolean, isUserGesture: Boolean, resultMsg: Message): Boolean {
            val opener = tabFor(view) ?: return false
            if (PopupPolicy.isBlocked(displayHost(view.url))) return false
            if (!isUserGesture) return false
            val tab = tabs.open(null, opener.isIncognito, select = true, after = opener)
            val wv = tab.webView ?: return false
            (resultMsg.obj as WebView.WebViewTransport).webView = wv
            resultMsg.sendToTarget()
            return true
        }

        override fun onCloseWindow(window: WebView) {
            tabFor(window)?.let { tabs.close(it) }
            if (current == null) openNewTab(false, false)
        }

        override fun onShowCustomView(view: View, callback: CustomViewCallback) {
            // 正常情况下 aether-player.js 接管了全屏，这里只是兜底
            if (customView != null) { callback.onCustomViewHidden(); return }
            customView = view
            customViewCallback = callback
            view.setBackgroundColor(Color.BLACK)
            root.addView(view, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            WindowInsetsControllerCompat(window, root).hide(WindowInsetsCompat.Type.systemBars())
        }

        override fun onHideCustomView() = hideCustomView()

        override fun onShowFileChooser(webView: WebView, callback: ValueCallback<Array<Uri>>, params: FileChooserParams): Boolean {
            fileCallback?.onReceiveValue(null)
            fileCallback = callback
            return runCatching { startActivityForResult(params.createIntent(), 1); true }.getOrElse {
                fileCallback = null; false
            }
        }

        override fun getDefaultVideoPoster(): Bitmap = Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888)
    }
}

/** 首页只在模式真的变了时才重置（会翻回第 0 屏） */
private var lastStartIncognito: Boolean? = null
fun StartView.setIncognitoIfChanged(incognito: Boolean) {
    if (lastStartIncognito == incognito) return
    lastStartIncognito = incognito
    setIncognito(incognito)
}
