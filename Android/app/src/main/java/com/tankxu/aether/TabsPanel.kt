package com.tankxu.aether

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.text.TextUtils
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * 标签页总览：顶部分段（标签页 / 无痕），卡片网格（网页截图 + 标题），
 * 横滑卡片关闭；底部「全部关闭」在一侧，「完成」和「+」在边缘竖线那一侧。
 */
@SuppressLint("ViewConstructor")
class TabsPanel(
    context: Context,
    private val manager: TabManager,
    startIncognito: Boolean,
    private val insets: () -> Pair<Int, Int>,
) : FrameLayout(context) {
    var onSelect: ((Tab) -> Unit)? = null
    var onNew: ((Boolean) -> Unit)? = null
    var onDone: (() -> Unit)? = null
    var onClose: ((Tab) -> Unit)? = null
    var onCloseAll: ((Boolean) -> Unit)? = null
    var onProfileMenu: ((View) -> Unit)? = null

    private var incognito = startIncognito
    private val dark get() = incognito || context.isDarkMode
    private val scroll = ScrollView(context)
    private val grid = ManualLayout(context)
    private val header = LinearLayout(context)
    private val segments = LinearLayout(context)
    private val bottom = FrameLayout(context)
    private val empty = TextView(context)
    private val avatar = ImageView(context)

    init {
        isClickable = true
        scroll.isVerticalScrollBarEnabled = false
        scroll.isFillViewport = true
        scroll.addView(grid, LayoutParams(MATCH, WRAP))
        grid.measureHeight = { w -> gridHeight(w) }
        grid.onLayoutChildren = { _, w, _ -> layoutCards(w) }
        grid.setOnClickListener { onDone?.invoke() }
        addView(scroll, LayoutParams(MATCH, MATCH))
        addView(empty, LayoutParams(MATCH, WRAP, Gravity.CENTER))
        empty.gravity = Gravity.CENTER
        empty.textSize = 17f

        header.orientation = LinearLayout.HORIZONTAL
        header.gravity = Gravity.CENTER_VERTICAL
        avatar.setOnClickListener { onProfileMenu?.invoke(it) }
        header.addView(avatar, LinearLayout.LayoutParams(dp(34), dp(34)))
        segments.orientation = LinearLayout.HORIZONTAL
        segments.setPadding(dp(3), dp(3), dp(3), dp(3))
        header.addView(segments, LinearLayout.LayoutParams(0, dp(36), 1f).apply { marginStart = dp(12); marginEnd = dp(46) })
        addView(header, LayoutParams(MATCH, dp(44)))
        addView(bottom, LayoutParams(MATCH, dp(60)))
        render()
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val (top, bot) = insets()
        val w = r - l
        val h = b - t
        header.measure(MeasureSpec.makeMeasureSpec(w - dp(32), MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(dp(44), MeasureSpec.EXACTLY))
        header.layout(dp(16), top + dp(6), w - dp(16), top + dp(50))
        bottom.measure(MeasureSpec.makeMeasureSpec(w - dp(32), MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(dp(48), MeasureSpec.EXACTLY))
        bottom.layout(dp(16), h - bot - dp(58), w - dp(16), h - bot - dp(10))
        scroll.measure(MeasureSpec.makeMeasureSpec(w, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(h, MeasureSpec.EXACTLY))
        scroll.layout(0, 0, w, h)
        scroll.setPadding(0, top + dp(60), 0, bot + dp(70))
        scroll.clipToPadding = false
        empty.measure(MeasureSpec.makeMeasureSpec(w, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED))
        empty.layout(0, (h - empty.measuredHeight) / 2, w, (h + empty.measuredHeight) / 2)
    }

    private fun columns(w: Int): Int {
        val wDp = w / resources.displayMetrics.density
        return when {
            context.isTablet -> min(7, max(4, (wDp / 200).toInt()))
            wDp > 600 -> 4
            else -> 2
        }
    }

    private val cards = mutableListOf<View>()

    private fun cardHeight(w: Int): Int {
        val cols = columns(w)
        val cw = (w - dp(16) * 2 - dp(14) * (cols - 1)) / cols
        val landscape = width > height
        return if (landscape && !context.isTablet) (cw * 0.75f).toInt() else (cw * 1.45f).toInt() + dp(24)
    }

    private fun gridHeight(w: Int): Int {
        val cols = columns(w)
        val rows = (cards.size + cols - 1) / cols
        return max(rows * (cardHeight(w) + dp(14)), scroll.height - scroll.paddingTop - scroll.paddingBottom)
    }

    private fun layoutCards(w: Int) {
        val cols = columns(w)
        val gap = dp(14)
        val side = dp(16)
        val cw = (w - side * 2 - gap * (cols - 1)) / cols
        val landscape = width > height
        val ch = if (landscape && !context.isTablet) (cw * 0.75f).toInt() else (cw * 1.45f).toInt() + dp(24)
        for ((i, card) in cards.withIndex()) {
            val x = side + (i % cols) * (cw + gap)
            val y = (i / cols) * (ch + gap)
            card.measure(MeasureSpec.makeMeasureSpec(cw, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(ch, MeasureSpec.EXACTLY))
            card.layout(x, y, x + cw, y + ch)
        }
    }

    fun render() {
        setBackgroundColor(if (dark) Color.rgb(16, 16, 18) else Color.rgb(236, 236, 241))
        avatar.setImageBitmap(Avatars.bitmap(ProfileStore.current, dp(34)))
        avatar.visibility = if (incognito) View.INVISIBLE else View.VISIBLE

        segments.removeAllViews()
        segments.background = GradientDrawable().apply { cornerRadius = dp(18f); setColor(if (dark) Color.argb(50, 255, 255, 255) else Color.argb(20, 0, 0, 0)) }
        for ((title, value) in listOf(L("标签页") to false, L("无痕") to true)) {
            val count = manager.tabs(value).count { !it.isBlank }
            val t = context.label(if (count > 0) "$title · $count" else title, 14f, Palette.label(dark), bold = true)
            t.gravity = Gravity.CENTER
            if (value == incognito) t.background = GradientDrawable().apply { cornerRadius = dp(15f); setColor(if (dark) Color.argb(70, 255, 255, 255) else Color.WHITE) }
            t.setOnClickListener { incognito = value; render(); requestLayout() }
            segments.addView(t, LinearLayout.LayoutParams(0, MATCH, 1f))
        }

        bottom.removeAllViews()
        val closeAll = context.label(L("全部关闭"), 16f, Palette.label(dark))
        closeAll.gravity = Gravity.CENTER
        closeAll.setPadding(dp(16), 0, dp(16), 0)
        closeAll.background = GlassDrawable(dark)
        closeAll.setOnClickListener { onCloseAll?.invoke(incognito) }
        val done = context.label(L("完成"), 16f, Palette.label(dark), bold = true)
        done.gravity = Gravity.CENTER
        done.setPadding(dp(18), 0, dp(18), 0)
        done.background = GlassDrawable(dark)
        done.setOnClickListener { onDone?.invoke() }
        val plus = GlassButton(context, R.drawable.ic_add)
        plus.dark = dark
        plus.setOnClickListener { onNew?.invoke(incognito) }
        val right = Prefs.handleSide == Side.RIGHT
        val group = LinearLayout(context)
        group.orientation = LinearLayout.HORIZONTAL
        group.addView(if (right) done else plus, LinearLayout.LayoutParams(if (right) WRAP else dp(48), dp(48)))
        group.addView(View(context), LinearLayout.LayoutParams(dp(10), 1))
        group.addView(if (right) plus else done, LinearLayout.LayoutParams(if (right) dp(48) else WRAP, dp(48)))
        bottom.addView(group, LayoutParams(WRAP, dp(48), if (right) Gravity.END else Gravity.START))
        val hasTabs = manager.tabs(incognito).any { !it.isBlank }
        if (hasTabs) bottom.addView(closeAll, LayoutParams(WRAP, dp(48), if (right) Gravity.START else Gravity.END))

        grid.removeAllViews()
        cards.clear()
        // 主页在实现上是空白标签页，但不算进标签页列表
        for (tab in manager.tabs(incognito).filter { !it.isBlank }) {
            val card = card(tab)
            cards.add(card)
            grid.addView(card)
        }
        empty.text = if (incognito) L("没有无痕标签页") else L("没有标签页")
        empty.setTextColor(Palette.secondary(dark))
        empty.visibility = if (cards.isEmpty()) View.VISIBLE else View.GONE
        requestLayout()
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun card(tab: Tab): View {
        val card = LinearLayout(context)
        card.orientation = LinearLayout.VERTICAL
        val thumb = FrameLayout(context)
        val selected = tab === manager.current
        thumb.background = GradientDrawable().apply {
            cornerRadius = dp(18f)
            setColor(if (dark) Color.rgb(40, 40, 44) else Color.WHITE)
            if (selected) setStroke(dp(3), Palette.tint)
        }
        thumb.elevation = dp(4f)
        thumb.outlineProvider = android.view.ViewOutlineProvider.BACKGROUND
        thumb.clipToOutline = true
        val shot = tab.snapshot
        if (shot != null) {
            val iv = ImageView(context)
            iv.setImageBitmap(shot)
            iv.scaleType = ImageView.ScaleType.MATRIX
            thumb.addView(iv, LayoutParams(MATCH, MATCH))
            // 按宽度铺满、只裁掉下面（看得到页面顶部的完整宽度）
            iv.addOnLayoutChangeListener { v, _, _, _, _, _, _, _, _ ->
                val m = android.graphics.Matrix()
                val s = max(v.width / shot.width.toFloat(), v.height / shot.height.toFloat()).let { fill ->
                    val byWidth = v.width / shot.width.toFloat()
                    if (shot.height * byWidth >= v.height) byWidth else fill
                }
                m.setScale(s, s)
                (v as ImageView).imageMatrix = m
            }
        } else {
            val icon = FaviconStore.get(tab.url)
            val iv = ImageView(context)
            if (icon != null) iv.setImageBitmap(icon) else { iv.setImageResource(R.drawable.ic_globe); iv.imageTintList = android.content.res.ColorStateList.valueOf(Palette.secondary(dark)) }
            thumb.addView(iv, LayoutParams(dp(40), dp(40), Gravity.CENTER))
        }
        val close = ImageView(context)
        close.setImageResource(R.drawable.ic_close)
        close.imageTintList = android.content.res.ColorStateList.valueOf(Color.WHITE)
        close.background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(Color.argb(140, 0, 0, 0)) }
        close.setPadding(dp(5), dp(5), dp(5), dp(5))
        close.setOnClickListener { dissolve(card, tab) }
        thumb.addView(close, LayoutParams(dp(26), dp(26), Gravity.END or Gravity.TOP).apply { setMargins(0, dp(8), dp(8), 0) })
        card.addView(thumb, LinearLayout.LayoutParams(MATCH, 0, 1f))

        val titleRow = LinearLayout(context)
        titleRow.orientation = LinearLayout.HORIZONTAL
        titleRow.gravity = Gravity.CENTER
        FaviconStore.get(tab.url)?.let { titleRow.addView(ImageView(context).apply { setImageBitmap(it) }, LinearLayout.LayoutParams(dp(14), dp(14)).apply { marginEnd = dp(5) }) }
        val title = context.label(tab.title.ifBlank { displayHost(tab.url) ?: L("主页") }, 12.5f, Palette.label(dark))
        title.maxLines = 1
        title.ellipsize = TextUtils.TruncateAt.END
        titleRow.addView(title, LinearLayout.LayoutParams(WRAP, WRAP))
        card.addView(titleRow, LinearLayout.LayoutParams(MATCH, dp(24)).apply { topMargin = dp(4) })

        // 横向滑动卡片：跟手、变淡；滑够距离松手就飞出去关闭
        var downX = 0f
        var downY = 0f
        var swiping = false
        card.setOnTouchListener { v, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> { downX = e.rawX; downY = e.rawY; swiping = false }
                MotionEvent.ACTION_MOVE -> {
                    val dx = e.rawX - downX
                    if (!swiping && abs(dx) > dp(12f) && abs(dx) > abs(e.rawY - downY) * 1.5f) {
                        swiping = true
                        v.parent.requestDisallowInterceptTouchEvent(true)
                    }
                    if (swiping) { v.translationX = dx; v.alpha = 1f - min(0.7f, abs(dx) / v.width) }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (swiping) {
                        val dx = e.rawX - downX
                        if (abs(dx) > v.width * 0.4f) {
                            v.animate().translationX(if (dx > 0) v.width * 1.5f else -v.width * 1.5f).alpha(0f).setDuration(180).withEndAction { onClose?.invoke(tab); render() }.start()
                        } else v.animate().translationX(0f).alpha(1f).setDuration(200).start()
                        swiping = false
                        return@setOnTouchListener true
                    }
                }
            }
            false
        }
        card.setOnClickListener { onSelect?.invoke(tab) }
        card.setOnLongClickListener {
            GlassMenu.show(this, it, listOf(MenuGroup(listOf(
                MenuAction(L("关闭标签页"), R.drawable.ic_close, destructive = true) { dissolve(card, tab) },
            ))), upward = false, dark = dark)
            true
        }
        return card
    }

    private fun dissolve(card: View, tab: Tab) {
        card.animate().scaleX(0.85f).scaleY(0.85f).alpha(0f).setDuration(200).withEndAction {
            onClose?.invoke(tab)
            render()
        }.start()
    }
}

/** 全屏面板的通用外壳：顶部标题 + 完成，内容可滚动 */
open class SheetPanel(context: Context, title: String, protected val dark: Boolean = context.isDarkMode, private val insets: () -> Pair<Int, Int>) : FrameLayout(context) {
    var onDone: (() -> Unit)? = null
    protected val content = LinearLayout(context)
    protected val scroll = ScrollView(context)
    private val bar = FrameLayout(context)
    protected val titleView = context.label(title, 17f, Palette.label(dark), bold = true)
    protected val trailing = LinearLayout(context)

    init {
        isClickable = true
        setBackgroundColor(Palette.groupedBackground(dark))
        content.orientation = LinearLayout.VERTICAL
        content.setPadding(dp(16), dp(8), dp(16), dp(24))
        scroll.addView(content, LayoutParams(MATCH, WRAP))
        scroll.isVerticalScrollBarEnabled = false
        addView(scroll)
        titleView.gravity = Gravity.CENTER
        bar.addView(titleView, LayoutParams(MATCH, MATCH))
        val done = context.label(L("完成"), 17f, Palette.tint, bold = true)
        done.gravity = Gravity.CENTER
        done.setPadding(dp(16), 0, dp(16), 0)
        done.setOnClickListener { onDone?.invoke() }
        trailing.orientation = LinearLayout.HORIZONTAL
        trailing.gravity = Gravity.CENTER_VERTICAL
        trailing.addView(done, LinearLayout.LayoutParams(WRAP, MATCH))
        bar.addView(trailing, LayoutParams(WRAP, MATCH, Gravity.END))
        bar.setBackgroundColor(Palette.groupedBackground(dark))
        addView(bar)
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val (top, bot) = insets()
        val w = r - l
        bar.measure(MeasureSpec.makeMeasureSpec(w, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(dp(52), MeasureSpec.EXACTLY))
        bar.layout(0, top, w, top + dp(52))
        scroll.measure(MeasureSpec.makeMeasureSpec(w, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(b - t - top - dp(52), MeasureSpec.EXACTLY))
        scroll.layout(0, top + dp(52), w, b - t)
        // 大屏上内容不要太宽
        val pad = max(dp(16), (w - dp(680)) / 2)
        content.setPadding(pad, dp(8), pad, bot + dp(24))
    }

    fun sectionHeader(text: String): TextView = context.label(text.uppercase(), 13f, Palette.secondary(dark)).apply {
        setPadding(dp(16), dp(20), dp(16), dp(8))
    }

    fun footer(text: String): TextView = context.label(text, 13f, Palette.secondary(dark)).apply {
        setPadding(dp(16), dp(8), dp(16), dp(4))
    }

    /** 圆角分组卡片 */
    fun group(vararg rows: View): LinearLayout {
        val g = LinearLayout(context)
        g.orientation = LinearLayout.VERTICAL
        g.background = GradientDrawable().apply { cornerRadius = dp(14f); setColor(Palette.cell(dark)) }
        g.clipToOutline = true
        g.outlineProvider = android.view.ViewOutlineProvider.BACKGROUND
        rows.forEachIndexed { i, r ->
            if (i > 0) g.addView(View(context).apply { setBackgroundColor(Palette.separator(dark)) }, LinearLayout.LayoutParams(MATCH, 1).apply { marginStart = dp(16) })
            g.addView(r)
        }
        return g
    }

    fun row(title: String, subtitle: String? = null, icon: android.graphics.Bitmap? = null, iconRes: Int = 0, value: String? = null,
            titleColor: Int = Palette.label(dark), accessory: View? = null, onClick: (() -> Unit)? = null): LinearLayout {
        val row = LinearLayout(context)
        row.orientation = LinearLayout.HORIZONTAL
        row.gravity = Gravity.CENTER_VERTICAL
        row.minimumHeight = dp(50)
        row.setPadding(dp(16), dp(8), dp(16), dp(8))
        if (icon != null) row.addView(ImageView(context).apply { setImageBitmap(icon) }, LinearLayout.LayoutParams(dp(24), dp(24)).apply { marginEnd = dp(12) })
        else if (iconRes != 0) row.addView(context.icon(iconRes, Palette.secondary(dark), 22).apply { (layoutParams as LinearLayout.LayoutParams).marginEnd = dp(12) })
        val texts = LinearLayout(context)
        texts.orientation = LinearLayout.VERTICAL
        val t = context.label(title, 16f, titleColor)
        t.maxLines = 2
        t.ellipsize = TextUtils.TruncateAt.END
        texts.addView(t)
        if (!subtitle.isNullOrEmpty()) {
            val s = context.label(subtitle, 13f, Palette.secondary(dark))
            s.maxLines = 2
            s.ellipsize = TextUtils.TruncateAt.END
            texts.addView(s, LinearLayout.LayoutParams(WRAP, WRAP).apply { topMargin = dp(3) })
        }
        row.addView(texts, LinearLayout.LayoutParams(0, WRAP, 1f))
        if (value != null) row.addView(context.label(value, 16f, Palette.secondary(dark)))
        if (accessory != null) row.addView(accessory)
        if (onClick != null) {
            row.setOnClickListener { onClick() }
            row.background = android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(Palette.separator(dark)), null, android.graphics.drawable.ColorDrawable(Color.WHITE))
        }
        return row
    }

    fun toggle(title: String, subtitle: String? = null, checked: Boolean, onChange: (Boolean) -> Unit): LinearLayout {
        val sw = android.widget.Switch(context)
        sw.isChecked = checked
        sw.setOnCheckedChangeListener { _, v -> onChange(v) }
        val r = row(title, subtitle, accessory = sw)
        r.setOnClickListener { sw.toggle() }
        return r
    }
}

fun ViewGroup.slideIn(v: View) {
    addView(v, FrameLayout.LayoutParams(MATCH, MATCH))
    v.translationY = height * 0.06f
    v.alpha = 0f
    v.animate().translationY(0f).alpha(1f).setDuration(240).setInterpolator(android.view.animation.DecelerateInterpolator(2f)).start()
}

fun ViewGroup.slideOut(v: View) {
    v.animate().translationY(height * 0.06f).alpha(0f).setDuration(200).withEndAction { removeView(v) }.start()
}
