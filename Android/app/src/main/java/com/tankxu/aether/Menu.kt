package com.tankxu.aether

import android.annotation.SuppressLint
import android.content.res.ColorStateList
import android.graphics.Color
import android.text.TextUtils
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.animation.DecelerateInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import kotlin.math.max
import kotlin.math.min

// 仿 iOS 的 UIMenu：玻璃卡片，分组之间有分隔；紧凑分组是一排横向的小按钮（图标在上、文字在下）。

sealed class MenuElement

class MenuAction(
    val title: String,
    val icon: Int = 0,
    val subtitle: String? = null,
    /** null：普通项；true/false：带勾选状态 */
    val checked: Boolean? = null,
    val destructive: Boolean = false,
    val action: () -> Unit,
) : MenuElement()

class SubMenu(
    val title: String,
    val icon: Int = 0,
    val subtitle: String? = null,
    val header: String? = null,
    val children: () -> List<MenuGroup>,
) : MenuElement()

class MenuGroup(val items: List<MenuElement>, val compact: Boolean = false)

object GlassMenu {
    private const val WIDTH = 260

    /**
     * groups 的顺序和 iOS 一样：向上展开时数组里越靠前越靠下（离手指越近）。
     * upward = false 时从按钮往下展开，顺序就是从上到下。
     */
    @SuppressLint("ClickableViewAccessibility")
    fun show(root: ViewGroup, anchor: View, groups: List<MenuGroup>, upward: Boolean = true, dark: Boolean = root.context.isDarkMode) {
        val context = root.context
        val scrim = FrameLayout(context)
        scrim.setOnTouchListener { _, e ->
            if (e.actionMasked == MotionEvent.ACTION_DOWN) dismiss(scrim)
            true
        }
        root.addView(scrim, FrameLayout.LayoutParams(MATCH, MATCH))

        val card = FrameLayout(context)
        card.background = GlassDrawable(dark, radius = context.dp(24f))
        card.elevation = context.dp(16f)
        card.roundOutline(context.dp(24f))
        card.clipToOutline = true
        val scroll = ScrollView(context)
        scroll.isVerticalScrollBarEnabled = false
        card.addView(scroll, FrameLayout.LayoutParams(MATCH, WRAP))
        scrim.addView(card, FrameLayout.LayoutParams(context.dp(WIDTH), WRAP))

        fun render(groups: List<MenuGroup>, header: String?, onBack: (() -> Unit)?) {
            val list = LinearLayout(context)
            list.orientation = LinearLayout.VERTICAL
            list.setPadding(0, context.dp(6), 0, context.dp(6))
            if (header != null || onBack != null) {
                list.addView(headerRow(context, header ?: "", dark, onBack))
                list.addView(separator(context, dark, thick = true))
            }
            val ordered = if (upward) groups.reversed() else groups
            ordered.filter { it.items.isNotEmpty() }.forEachIndexed { i, group ->
                if (i > 0) list.addView(separator(context, dark, thick = true))
                if (group.compact) {
                    val row = LinearLayout(context)
                    row.orientation = LinearLayout.HORIZONTAL
                    group.items.filterIsInstance<MenuAction>().forEachIndexed { j, item ->
                        if (j > 0) row.addView(View(context).apply { setBackgroundColor(Palette.separator(dark)) }, LinearLayout.LayoutParams(1, MATCH))
                        row.addView(compactItem(context, item, dark) { dismiss(scrim); item.action() }, LinearLayout.LayoutParams(0, context.dp(68), 1f))
                    }
                    list.addView(row)
                } else {
                    val items = if (upward) group.items else group.items
                    items.forEachIndexed { j, item ->
                        if (j > 0) list.addView(separator(context, dark, thick = false))
                        when (item) {
                            is MenuAction -> list.addView(row(context, item.title, item.subtitle, item.icon, item.checked, item.destructive, false, dark) {
                                dismiss(scrim); item.action()
                            })
                            is SubMenu -> list.addView(row(context, item.title, item.subtitle, item.icon, null, false, true, dark) {
                                val back = { render(groups, header, onBack) }
                                render(item.children(), item.header ?: item.title, back)
                            })
                        }
                    }
                }
            }
            scroll.removeAllViews()
            scroll.addView(list)
            (card.layoutParams as? FrameLayout.LayoutParams)?.let { it.height = WRAP; card.layoutParams = it }
            card.post { position(root, scrim, card, anchor, upward) }
        }
        card.alpha = 0f
        render(groups, null, null)
        card.post {
            card.pivotX = if (anchorOnRight(root, anchor)) card.width.toFloat() else 0f
            card.pivotY = if (upward) card.height.toFloat() else 0f
            card.scaleX = 0.6f; card.scaleY = 0.6f
            card.animate().alpha(1f).scaleX(1f).scaleY(1f).setDuration(220).setInterpolator(DecelerateInterpolator(2f)).start()
        }
    }

    private fun anchorOnRight(root: View, anchor: View): Boolean {
        val loc = IntArray(2); anchor.getLocationInWindow(loc)
        val rootLoc = IntArray(2); root.getLocationInWindow(rootLoc)
        return loc[0] - rootLoc[0] + anchor.width / 2 > root.width / 2
    }

    private fun position(root: ViewGroup, scrim: View, card: View, anchor: View, upward: Boolean) {
        val loc = IntArray(2); anchor.getLocationInWindow(loc)
        val rootLoc = IntArray(2); root.getLocationInWindow(rootLoc)
        val ax = loc[0] - rootLoc[0]
        val ay = loc[1] - rootLoc[1]
        val margin = root.context.dp(8)
        val maxH = root.height - margin * 2 - root.context.dp(24)
        if (card.height > maxH) card.layoutParams = (card.layoutParams as FrameLayout.LayoutParams).apply { height = maxH }
        val h = min(card.height, maxH)
        val x = if (anchorOnRight(root, anchor)) ax + anchor.width - card.width else ax
        val y = if (upward) ay + anchor.height - h else ay
        card.x = x.coerceIn(margin, max(margin, root.width - card.width - margin)).toFloat()
        card.y = y.coerceIn(margin + root.context.dp(24), max(margin, root.height - h - margin)).toFloat()
    }

    fun dismiss(scrim: View) {
        val card = (scrim as ViewGroup).getChildAt(0)
        card?.animate()?.alpha(0f)?.scaleX(0.9f)?.scaleY(0.9f)?.setDuration(150)?.withEndAction {
            (scrim.parent as? ViewGroup)?.removeView(scrim)
        }?.start() ?: (scrim.parent as? ViewGroup)?.removeView(scrim)
        scrim.setOnTouchListener(null)
        scrim.isClickable = false
    }

    private fun separator(context: android.content.Context, dark: Boolean, thick: Boolean): View = View(context).apply {
        setBackgroundColor(if (thick) (if (dark) Color.argb(60, 0, 0, 0) else Color.argb(18, 0, 0, 0)) else Palette.separator(dark))
        layoutParams = LinearLayout.LayoutParams(MATCH, if (thick) context.dp(8) else 1).apply {
            if (!thick) marginStart = context.dp(16)
        }
    }

    private fun headerRow(context: android.content.Context, title: String, dark: Boolean, onBack: (() -> Unit)?): View {
        val row = LinearLayout(context)
        row.orientation = LinearLayout.HORIZONTAL
        row.gravity = Gravity.CENTER_VERTICAL
        row.setPadding(context.dp(12), context.dp(10), context.dp(16), context.dp(10))
        if (onBack != null) {
            row.addView(context.icon(R.drawable.ic_chevron_left, Palette.tint, 22))
            row.setOnClickListener { onBack() }
        }
        val t = context.label(title, 13f, Palette.secondary(dark), bold = true)
        t.maxLines = 1; t.ellipsize = TextUtils.TruncateAt.END
        row.addView(t, LinearLayout.LayoutParams(0, WRAP, 1f).apply { marginStart = context.dp(4) })
        return row
    }

    private fun row(
        context: android.content.Context, title: String, subtitle: String?, icon: Int, checked: Boolean?,
        destructive: Boolean, chevron: Boolean, dark: Boolean, onClick: () -> Unit,
    ): View {
        val row = LinearLayout(context)
        row.orientation = LinearLayout.HORIZONTAL
        row.gravity = Gravity.CENTER_VERTICAL
        row.minimumHeight = context.dp(46)
        row.setPadding(context.dp(16), context.dp(8), context.dp(16), context.dp(8))
        val color = if (destructive) Color.rgb(255, 69, 58) else Palette.label(dark)
        // 勾选：iOS 把勾放在左边
        if (checked != null) {
            val check = ImageView(context)
            check.setImageResource(R.drawable.ic_check)
            check.imageTintList = ColorStateList.valueOf(color)
            check.visibility = if (checked) View.VISIBLE else View.INVISIBLE
            row.addView(check, LinearLayout.LayoutParams(context.dp(18), context.dp(18)).apply { marginEnd = context.dp(10) })
        }
        val texts = LinearLayout(context)
        texts.orientation = LinearLayout.VERTICAL
        val t = context.label(title, 16f, color)
        texts.addView(t)
        if (!subtitle.isNullOrEmpty()) {
            val s = context.label(subtitle, 12.5f, Palette.secondary(dark))
            s.maxLines = 2
            texts.addView(s, LinearLayout.LayoutParams(WRAP, WRAP).apply { topMargin = context.dp(2) })
        }
        row.addView(texts, LinearLayout.LayoutParams(0, WRAP, 1f))
        if (chevron) row.addView(context.icon(R.drawable.ic_chevron_right, Palette.secondary(dark), 20))
        if (icon != 0) row.addView(context.icon(icon, color, 21).apply {
            (layoutParams as LinearLayout.LayoutParams).marginStart = context.dp(10)
        })
        row.background = pressedBackground(dark)
        row.setOnClickListener { onClick() }
        return row
    }

    private fun compactItem(context: android.content.Context, item: MenuAction, dark: Boolean, onClick: () -> Unit): View {
        val col = LinearLayout(context)
        col.orientation = LinearLayout.VERTICAL
        col.gravity = Gravity.CENTER
        col.setPadding(context.dp(4), 0, context.dp(4), 0)
        val color = Palette.label(dark)
        if (item.icon != 0) col.addView(context.icon(item.icon, color, 22))
        val t = TextView(context)
        t.text = item.title
        t.textSize = 11.5f
        t.setTextColor(color)
        t.maxLines = 1
        t.ellipsize = TextUtils.TruncateAt.END
        t.gravity = Gravity.CENTER
        col.addView(t, LinearLayout.LayoutParams(WRAP, WRAP).apply { topMargin = context.dp(6) })
        col.background = pressedBackground(dark)
        col.setOnClickListener { onClick() }
        return col
    }

    private fun pressedBackground(dark: Boolean): android.graphics.drawable.Drawable {
        val pressed = android.graphics.drawable.ColorDrawable(if (dark) Color.argb(40, 255, 255, 255) else Color.argb(22, 0, 0, 0))
        return android.graphics.drawable.StateListDrawable().apply {
            addState(intArrayOf(android.R.attr.state_pressed), pressed)
            addState(intArrayOf(), android.graphics.drawable.ColorDrawable(Color.TRANSPARENT))
        }
    }
}
