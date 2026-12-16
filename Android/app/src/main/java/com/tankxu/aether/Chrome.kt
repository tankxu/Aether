package com.tankxu.aether

import android.annotation.SuppressLint
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.text.Editable
import android.text.InputType
import android.text.TextUtils
import android.text.TextWatcher
import android.view.GestureDetector
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

// MARK: - 贴边竖线

/**
 * 工具栏收起时唯一可见的东西：屏幕边缘一根细竖线。
 * 点一下展开工具栏；上下拖动换位置，拖到另一边就贴到另一边。
 */
@SuppressLint("ViewConstructor")
class EdgeHandleView(context: Context) : View(context) {
    companion object {
        const val W = 26
        const val H = 84
    }

    var side = Prefs.handleSide
        set(v) { field = v; invalidate() }
    var onTap: (() -> Unit)? = null
    /** 拖动结束：新的边、竖线中心在父视图中的 y */
    var onDrop: ((Side, Float) -> Unit)? = null
    var isDragging = false
        private set
    var incognito = false
        set(v) { field = v; invalidate() }

    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val rect = RectF()
    private var pillScale = 1f
    private var downX = 0f
    private var downY = 0f
    private var startX = 0f
    private var startY = 0f
    private var moved = false

    init {
        contentDescription = L("展开工具栏")
    }

    override fun onDraw(canvas: Canvas) {
        val w = dp(5f) * pillScale
        val h = dp(46f) * (if (pillScale > 1f) 1.15f else 1f)
        val x = if (side == Side.RIGHT) width - dp(2f) - dp(5f) else dp(2f)
        val cx = x + dp(5f) / 2
        rect.set(cx - w / 2, (height - h) / 2, cx + w / 2, (height + h) / 2)
        val dark = incognito || context.isDarkMode
        if (incognito) {
            fill.color = Color.argb(102, 255, 255, 255)
            stroke.color = Color.argb(77, 0, 0, 0)
        } else {
            // 深浅背景上都能看到：半透明主色 + 反色细描边
            fill.color = if (dark) Color.argb(90, 255, 255, 255) else Color.argb(90, 0, 0, 0)
            stroke.color = if (dark) Color.argb(128, 0, 0, 0) else Color.argb(128, 255, 255, 255)
        }
        stroke.strokeWidth = dp(0.5f)
        val r = rect.width() / 2
        canvas.drawRoundRect(rect, r, r, fill)
        canvas.drawRoundRect(rect, r, r, stroke)
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(e: MotionEvent): Boolean {
        val parent = parent as? View ?: return false
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = e.rawX; downY = e.rawY
                startX = x; startY = y
                moved = false
                return true
            }
            MotionEvent.ACTION_MOVE -> {
                val dx = e.rawX - downX
                val dy = e.rawY - downY
                if (!moved && (abs(dx) > dp(8f) || abs(dy) > dp(8f))) {
                    moved = true
                    isDragging = true
                    animateValue(1f, 1.4f, 150) { pillScale = it; invalidate() }
                }
                if (moved) {
                    x = startX + dx
                    y = startY + dy
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                if (moved) {
                    isDragging = false
                    val centerX = x + width / 2
                    val newSide = if (centerX < parent.width / 2) Side.LEFT else Side.RIGHT
                    animateValue(pillScale, 1f, 150) { pillScale = it; invalidate() }
                    onDrop?.invoke(newSide, y + height / 2)
                } else if (e.actionMasked == MotionEvent.ACTION_UP) {
                    haptic()
                    onTap?.invoke()
                }
            }
        }
        return true
    }
}

// MARK: - 底部工具栏（Safari 紧凑布局）

/**
 * 底部工具栏：拇指操作区。主页 / 新标签页 / 标签页 / ⋯ / ‹ 从上到下竖排成一列，和地址胶囊并排；
 * 这一列和胶囊里的刷新按钮都跟着边缘竖线在哪一侧。
 */
class BottomToolbarView(context: Context) : FrameLayout(context) {
    companion object {
        const val B = 48
        const val GAP = 10
        const val TOTAL = B * 5 + GAP * 4
    }

    var side = Prefs.handleSide
        set(v) { if (v != field) { field = v; requestLayout() } }
    var onBack: (() -> Unit)? = null
    var onBackLong: ((View) -> Unit)? = null
    var onHome: (() -> Unit)? = null
    var onNewTab: (() -> Unit)? = null
    var onAddress: (() -> Unit)? = null
    var onReload: (() -> Unit)? = null
    var onTabs: (() -> Unit)? = null
    var onSwitchTab: ((Int) -> Unit)? = null
    var onCollapse: (() -> Unit)? = null
    var onMore: ((View) -> Unit)? = null

    val backButton = GlassButton(context, R.drawable.ic_back, iconDp = 20)
    val moreButton = GlassButton(context, R.drawable.ic_more)
    private val homeButton = GlassButton(context, R.drawable.ic_home)
    private val tabsButton = GlassButton(context, R.drawable.ic_tabs, iconDp = 20)
    private val newTabButton = GlassButton(context, R.drawable.ic_add)
    private val pill = FrameLayout(context)
    private val pillGlass = GlassDrawable(context.isDarkMode)
    private val statusIcon = ImageView(context)
    private val hostLabel = TextView(context)
    private val hostRow = LinearLayout(context)
    private val reloadButton = ImageView(context)
    /** 在首页时只显示 ⋯ 和标签页两个按钮 */
    private var homeMode = false
    /** 首页时两个按钮跟着边缘竖线：竖线中心在本视图坐标里的 y */
    var homeAnchorY: Float? = null
        set(v) { if (v != field) { field = v; requestLayout() } }
    private var dark = context.isDarkMode

    init {
        clipChildren = false
        clipToPadding = false
        backButton.setOnClickListener { onBack?.invoke() }
        backButton.setOnLongClickListener { onBackLong?.invoke(it); true }
        homeButton.setOnClickListener { onHome?.invoke() }
        homeButton.contentDescription = L("主页")
        tabsButton.setOnClickListener { onTabs?.invoke() }
        tabsButton.contentDescription = L("全部标签页")
        newTabButton.setOnClickListener { onNewTab?.invoke() }
        newTabButton.contentDescription = L("新建标签页")
        moreButton.setOnClickListener { onMore?.invoke(it) }

        pill.background = pillGlass
        pill.elevation = dp(6f)
        pill.roundOutline()
        statusIcon.layoutParams = LinearLayout.LayoutParams(dp(15), dp(15)).apply { marginEnd = dp(6) }
        hostLabel.textSize = 16f
        hostLabel.setTypeface(hostLabel.typeface, android.graphics.Typeface.BOLD)
        hostLabel.maxLines = 1
        hostLabel.ellipsize = TextUtils.TruncateAt.MIDDLE
        hostRow.orientation = LinearLayout.HORIZONTAL
        hostRow.gravity = Gravity.CENTER_VERTICAL
        hostRow.addView(statusIcon)
        hostRow.addView(hostLabel, LinearLayout.LayoutParams(WRAP, WRAP))
        reloadButton.setImageResource(R.drawable.ic_reload)
        reloadButton.scaleType = ImageView.ScaleType.CENTER_INSIDE
        reloadButton.setPadding(dp(10), dp(10), dp(10), dp(10))
        reloadButton.setOnClickListener { onReload?.invoke() }
        pill.addView(hostRow, LayoutParams(WRAP, dp(24)))
        pill.addView(reloadButton, LayoutParams(dp(40), dp(40)))
        pill.setOnClickListener { onAddress?.invoke() }

        // 地址胶囊上：左右滑切换标签页，上滑打开标签页总览，下滑收起
        val detector = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
            override fun onFling(e1: MotionEvent?, e2: MotionEvent, vx: Float, vy: Float): Boolean {
                val dx = e2.x - (e1?.x ?: e2.x)
                val dy = e2.y - (e1?.y ?: e2.y)
                if (abs(dx) > abs(dy) && abs(dx) > dp(30f)) {
                    onSwitchTab?.invoke(if (dx < 0) 1 else -1); return true
                }
                if (abs(dy) > dp(24f)) {
                    if (dy < 0) onTabs?.invoke() else onCollapse?.invoke()
                    return true
                }
                return false
            }
        })
        @SuppressLint("ClickableViewAccessibility")
        pill.setOnTouchListener { _, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> pillGlass.pressed = true
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> pillGlass.pressed = false
            }
            detector.onTouchEvent(e)
        }

        for (v in listOf(pill, homeButton, moreButton, backButton, tabsButton, newTabButton)) {
            addView(v, LayoutParams(dp(B), dp(B)))
        }
        applyColors()
    }

    private fun applyColors() {
        for (b in listOf(backButton, moreButton, homeButton, tabsButton, newTabButton)) b.dark = dark
        pillGlass.dark = dark
        pillGlass.invalidateSelf()
        reloadButton.imageTintList = ColorStateList.valueOf(Palette.label(dark))
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val bb = dp(B)
        val gap = dp(GAP)
        val w = r - l
        val h = b - t
        val onRight = side == Side.RIGHT
        val columnX = if (onRight) w - bb else 0
        val rowY = h - bb
        fun place(v: View, x: Int, y: Int, ww: Int = bb, hh: Int = bb) = v.layout(x, y, x + ww, y + hh)
        fun slotY(n: Int) = rowY - n * (gap + bb)
        place(moreButton, columnX, slotY(1))
        place(homeButton, columnX, slotY(4))
        place(newTabButton, columnX, slotY(3))
        place(tabsButton, columnX, if (homeMode) slotY(0) else slotY(2))
        val anchor = homeAnchorY
        if (homeMode && anchor != null) {
            // 两颗按钮整体的中心对齐竖线，并限制在本视图内
            val y0 = min(max(anchor - bb - gap / 2f, -top.toFloat() + dp(40f)), (h - bb * 2 - gap).toFloat()).toInt()
            place(moreButton, columnX, y0)
            place(tabsButton, columnX, y0 + bb + gap)
        }
        place(backButton, columnX, rowY)
        val pillW = w - bb - gap
        pill.measure(MeasureSpec.makeMeasureSpec(pillW, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(bb, MeasureSpec.EXACTLY))
        place(pill, if (onRight) 0 else bb + gap, rowY, pillW, bb)

        val reload = dp(40)
        reloadButton.layout(if (onRight) pillW - dp(4) - reload else dp(4), (bb - reload) / 2, (if (onRight) pillW - dp(4) else dp(4) + reload), (bb + reload) / 2)
        // 域名在胶囊里居中，空间不够时让开刷新按钮
        val maxWidth = pillW - dp(16) - reload - dp(6)
        hostRow.measure(MeasureSpec.makeMeasureSpec(maxWidth, MeasureSpec.AT_MOST), MeasureSpec.makeMeasureSpec(dp(24), MeasureSpec.EXACTLY))
        val rowW = min(hostRow.measuredWidth, maxWidth)
        var x = (pillW - rowW) / 2
        x = if (onRight) min(x, pillW - dp(4) - reload - dp(2) - rowW) else max(x, dp(4) + reload + dp(2))
        hostRow.layout(x, (bb - dp(24)) / 2, x + rowW, (bb + dp(24)) / 2)
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        super.onMeasure(widthMeasureSpec, heightMeasureSpec)
        for (i in 0 until childCount) {
            val c = getChildAt(i)
            if (c !== pill) c.measure(MeasureSpec.makeMeasureSpec(dp(B), MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(dp(B), MeasureSpec.EXACTLY))
        }
    }

    fun update(tab: Tab?) {
        val incognito = tab?.isIncognito ?: false
        val host = if (tab == null || tab.isBlank) null else displayHost(tab.url)
        homeMode = tab?.isBlank ?: true
        for (v in listOf(pill, backButton, homeButton, newTabButton)) v.visibility = if (homeMode) View.GONE else View.VISIBLE
        // 首页始终是深色背景，工具栏跟着用深色
        dark = incognito || host == null || context.isDarkMode
        applyColors()
        hostLabel.text = host ?: L("搜索或输入网址")
        hostLabel.setTextColor(if (host == null) Palette.secondary(dark) else Palette.label(dark))
        val icon = when {
            incognito -> R.drawable.ic_incognito
            host == null -> R.drawable.ic_search
            tab?.url?.startsWith("https://") == true -> R.drawable.ic_lock
            else -> 0
        }
        statusIcon.visibility = if (icon == 0) View.GONE else View.VISIBLE
        if (icon != 0) statusIcon.setImageResource(icon)
        statusIcon.imageTintList = ColorStateList.valueOf(Palette.secondary(dark))
        reloadButton.setImageResource(if (tab?.isLoading == true) R.drawable.ic_close else R.drawable.ic_reload)
        reloadButton.visibility = if (host == null) View.GONE else View.VISIBLE
        requestLayout()
    }
}

// MARK: - 地址输入（键盘上方的玻璃胶囊 + 关闭按钮）

class AddressInputView(context: Context) : LinearLayout(context) {
    var onSubmit: ((String) -> Unit)? = null
    var onCancel: (() -> Unit)? = null
    var onTextChange: ((String) -> Unit)? = null

    val field = EditText(context)
    private val capsule = LinearLayout(context)
    private val glass = GlassDrawable(context.isDarkMode)
    private val closeButton = GlassButton(context, R.drawable.ic_close)
    private val searchIcon = ImageView(context)

    init {
        orientation = HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        capsule.background = glass
        capsule.elevation = dp(6f)
        capsule.roundOutline()
        capsule.orientation = HORIZONTAL
        capsule.gravity = Gravity.CENTER_VERTICAL
        capsule.setPadding(dp(16), 0, dp(12), 0)
        searchIcon.setImageResource(R.drawable.ic_search)
        capsule.addView(searchIcon, LayoutParams(dp(18), dp(18)).apply { marginEnd = dp(8) })
        field.hint = L("搜索或输入网址")
        field.background = null
        field.textSize = 17f
        field.isSingleLine = true
        field.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        field.imeOptions = EditorInfo.IME_ACTION_GO or EditorInfo.IME_FLAG_NO_EXTRACT_UI
        field.setSelectAllOnFocus(true)
        field.setPadding(0, 0, 0, 0)
        field.setOnEditorActionListener { _, action, event ->
            if (action == EditorInfo.IME_ACTION_GO || event?.keyCode == KeyEvent.KEYCODE_ENTER) {
                onSubmit?.invoke(field.text.toString()); true
            } else false
        }
        field.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {}
            override fun afterTextChanged(s: Editable?) { onTextChange?.invoke(s?.toString() ?: "") }
        })
        capsule.addView(field, LayoutParams(0, MATCH, 1f))
        addView(capsule, LayoutParams(0, dp(BottomToolbarView.B), 1f))
        closeButton.setOnClickListener { onCancel?.invoke() }
        addView(closeButton, LayoutParams(dp(48), dp(48)).apply { marginStart = dp(10) })
        setIncognito(false)
    }

    fun setIncognito(incognito: Boolean) {
        val dark = incognito || context.isDarkMode
        glass.dark = dark
        glass.invalidateSelf()
        closeButton.dark = dark
        field.setTextColor(Palette.label(dark))
        field.setHintTextColor(Palette.secondary(dark))
        searchIcon.imageTintList = ColorStateList.valueOf(Palette.secondary(dark))
    }

    fun focus(text: String) {
        field.setText(text)
        field.requestFocus()
        field.selectAll()
        val imm = context.getSystemService(InputMethodManager::class.java)
        field.post { imm.showSoftInput(field, InputMethodManager.SHOW_IMPLICIT) }
    }

    fun dismissKeyboard() {
        context.getSystemService(InputMethodManager::class.java).hideSoftInputFromWindow(field.windowToken, 0)
        field.clearFocus()
    }
}

/** 地址栏联想：历史记录和收藏里匹配的网址，玻璃卡片 */
class SuggestionsView(context: Context) : LinearLayout(context) {
    var onPick: ((String) -> Unit)? = null
    private val glass = GlassDrawable(context.isDarkMode, radius = dp(22f))
    private var dark = false

    init {
        orientation = VERTICAL
        background = glass
        elevation = dp(6f)
        roundOutline(dp(22f))
        setPadding(0, dp(6), 0, dp(6))
        visibility = GONE
    }

    fun update(query: String, incognito: Boolean) {
        dark = incognito || context.isDarkMode
        glass.dark = dark
        removeAllViews()
        val q = query.trim().lowercase()
        if (q.isEmpty()) { visibility = GONE; return }
        AppLibrary.ensureLoaded()
        val favorites = AppLibrary.apps.filter { it.title.lowercase().contains(q) || it.url.lowercase().contains(q) }.take(3)
        val history = if (incognito) emptyList() else HistoryStore.suggestions(q).filter { h -> favorites.none { it.url == h.url } }
        val rows = favorites.map { Triple(it.title, it.url, R.drawable.ic_star) } + history.map { Triple(it.title, it.url, R.drawable.ic_history) }
        for ((title, url, icon) in rows.take(6)) addView(row(title, url, icon))
        visibility = if (childCount > 0) VISIBLE else GONE
    }

    private fun row(title: String, url: String, iconRes: Int): View {
        val row = LinearLayout(context)
        row.orientation = HORIZONTAL
        row.gravity = Gravity.CENTER_VERTICAL
        row.setPadding(dp(16), dp(8), dp(16), dp(8))
        val icon = FaviconStore.get(url)
        val iv = ImageView(context)
        if (icon != null) iv.setImageBitmap(icon) else {
            iv.setImageResource(iconRes)
            iv.imageTintList = ColorStateList.valueOf(Palette.secondary(dark))
        }
        row.addView(iv, LayoutParams(dp(20), dp(20)).apply { marginEnd = dp(12) })
        val texts = LinearLayout(context)
        texts.orientation = VERTICAL
        val t = context.label(title.ifBlank { displayHost(url) ?: url }, 15f, Palette.label(dark))
        t.maxLines = 1; t.ellipsize = TextUtils.TruncateAt.END
        val u = context.label(displayHost(url) ?: url, 12f, Palette.secondary(dark))
        u.maxLines = 1
        texts.addView(t)
        texts.addView(u, LayoutParams(WRAP, WRAP).apply { topMargin = dp(2) })
        row.addView(texts, LayoutParams(0, WRAP, 1f))
        row.setOnClickListener { onPick?.invoke(url) }
        return row
    }
}

// MARK: - 顶部加载进度

class LoadingBarView(context: Context) : View(context) {
    private val paint = Paint().apply { color = Palette.tint }
    private var progress = 0f

    fun set(progress: Int, loading: Boolean) {
        val visible = loading && progress < 100
        if (visible && alpha == 0f) this.progress = 0f
        animateValue(this.progress, progress / 100f, 200) { this.progress = it; invalidate() }
        animate().alpha(if (visible) 1f else 0f).setStartDelay(if (visible) 0 else 200).setDuration(250).start()
    }

    override fun onDraw(canvas: Canvas) {
        canvas.drawRect(0f, 0f, width * progress, height.toFloat(), paint)
    }

    init { alpha = 0f }
}

/** 屏幕中下方的提示气泡 */
class ToastView(context: Context) : TextView(context) {
    init {
        textSize = 14f
        setTextColor(Color.WHITE)
        gravity = Gravity.CENTER
        setPadding(dp(18), dp(11), dp(18), dp(11))
        background = GlassDrawable(true)
        elevation = dp(8f)
        alpha = 0f
        maxWidth = dp(320)
    }

    private val hide = Runnable { animate().alpha(0f).setDuration(250).start() }

    fun show(message: String) {
        text = message
        removeCallbacks(hide)
        animate().alpha(1f).setDuration(200).start()
        postDelayed(hide, 2200)
    }
}

fun ViewGroup.removeSelf(v: View?) { if (v?.parent === this) removeView(v) }
