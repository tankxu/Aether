package com.tankxu.aether

import android.animation.ValueAnimator
import android.content.Context
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.LinearGradient
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import android.view.animation.OvershootInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.min

fun Context.dp(v: Float): Float = v * resources.displayMetrics.density
fun Context.dp(v: Int): Int = (v * resources.displayMetrics.density + 0.5f).toInt()
fun View.dp(v: Float): Float = context.dp(v)
fun View.dp(v: Int): Int = context.dp(v)

val Context.isDarkMode: Boolean
    get() = (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES

/** 平板（最短边 ≥ 600dp）：和 iPad 一样，全屏播放不强制转屏 */
val Context.isTablet: Boolean get() = resources.configuration.smallestScreenWidthDp >= 600

fun View.haptic(strong: Boolean = false) {
    performHapticFeedback(if (strong) HapticFeedbackConstants.CONTEXT_CLICK else HapticFeedbackConstants.CLOCK_TICK)
}

/** 深浅两套前景色（对应 iOS 的 .label / .secondaryLabel） */
object Palette {
    fun label(dark: Boolean) = if (dark) Color.WHITE else Color.rgb(17, 17, 20)
    fun secondary(dark: Boolean) = if (dark) Color.argb(150, 235, 235, 245) else Color.argb(150, 60, 60, 67)
    fun background(dark: Boolean) = if (dark) Color.BLACK else Color.WHITE
    fun groupedBackground(dark: Boolean) = if (dark) Color.rgb(0, 0, 0) else Color.rgb(242, 242, 247)
    fun cell(dark: Boolean) = if (dark) Color.rgb(28, 28, 30) else Color.WHITE
    fun separator(dark: Boolean) = if (dark) Color.argb(90, 84, 84, 88) else Color.argb(74, 60, 60, 67)
    const val tint = 0xFF0A84FF.toInt()
}

/**
 * 仿液态玻璃：半透明底色 + 顶部高光渐变 + 细描边 + 柔和阴影（阴影由 elevation 提供）。
 * Android 没有系统玻璃材质，也不能实时模糊背后的网页，只能做到"看起来像"。
 */
class GlassDrawable(
    var dark: Boolean,
    private val radius: Float? = null,
    private val clear: Boolean = false,
) : Drawable() {
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private val shine = Paint(Paint.ANTI_ALIAS_FLAG)
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val rect = RectF()
    var pressed = false
        set(v) { field = v; invalidateSelf() }

    override fun draw(canvas: Canvas) {
        val b = bounds
        rect.set(b.left.toFloat(), b.top.toFloat(), b.right.toFloat(), b.bottom.toFloat())
        val r = radius ?: (min(rect.width(), rect.height()) / 2)
        fill.color = when {
            clear -> Color.argb(if (pressed) 120 else 80, 30, 30, 34)
            dark -> Color.argb(if (pressed) 235 else 205, 44, 44, 48)
            else -> Color.argb(if (pressed) 235 else 210, 250, 250, 252)
        }
        canvas.drawRoundRect(rect, r, r, fill)
        shine.shader = LinearGradient(0f, rect.top, 0f, rect.top + rect.height() * 0.6f,
            Color.argb(if (dark || clear) 46 else 120, 255, 255, 255), Color.TRANSPARENT, Shader.TileMode.CLAMP)
        canvas.drawRoundRect(rect, r, r, shine)
        stroke.strokeWidth = 1f
        stroke.color = if (dark || clear) Color.argb(60, 255, 255, 255) else Color.argb(40, 0, 0, 0)
        rect.inset(0.5f, 0.5f)
        canvas.drawRoundRect(rect, r, r, stroke)
    }

    override fun setAlpha(alpha: Int) {}
    override fun setColorFilter(colorFilter: ColorFilter?) {}
    @Deprecated("Deprecated in Java")
    override fun getOpacity() = PixelFormat.TRANSLUCENT
}

/** 圆角外轮廓：给 elevation 阴影用 */
fun View.roundOutline(radius: Float? = null) {
    outlineProvider = object : ViewOutlineProvider() {
        override fun getOutline(view: View, outline: Outline) {
            val r = radius ?: (min(view.width, view.height) / 2f)
            outline.setRoundRect(0, 0, view.width, view.height, r)
        }
    }
    clipToOutline = false
}

/** 液态玻璃圆形按钮（Glass.circleButton） */
class GlassButton(context: Context, icon: Int, val sizeDp: Int = 48, iconDp: Int = 22, private val clear: Boolean = false) : FrameLayout(context) {
    private val glass = GlassDrawable(context.isDarkMode, clear = clear)
    val image = ImageView(context)
    var dark: Boolean = context.isDarkMode
        set(v) {
            field = v; glass.dark = v
            image.imageTintList = ColorStateList.valueOf(if (clear) Color.WHITE else Palette.label(v))
            glass.invalidateSelf()
        }

    init {
        background = glass
        elevation = dp(if (clear) 0f else 6f)
        roundOutline()
        image.setImageResource(icon)
        addView(image, LayoutParams(dp(iconDp), dp(iconDp), Gravity.CENTER))
        dark = context.isDarkMode
        isClickable = true
        isFocusable = true
        pressFeedback(this) { glass.pressed = it }
    }

    fun setIcon(icon: Int) = image.setImageResource(icon)
}

/** 按下时略微放大（像液态玻璃的按压反馈） */
fun pressFeedback(view: View, onPressed: ((Boolean) -> Unit)? = null) {
    view.setOnTouchListener { v, e ->
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                onPressed?.invoke(true)
                v.animate().scaleX(1.08f).scaleY(1.08f).setDuration(120).start()
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                onPressed?.invoke(false)
                v.animate().scaleX(1f).scaleY(1f).setDuration(260).setInterpolator(OvershootInterpolator(2f)).start()
            }
        }
        false
    }
}

fun Context.label(text: String, sizeSp: Float, color: Int, bold: Boolean = false): TextView = TextView(this).apply {
    this.text = text
    textSize = sizeSp
    setTextColor(color)
    if (bold) typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
    includeFontPadding = false
}

fun Context.icon(res: Int, color: Int, sizeDp: Int = 22): ImageView = ImageView(this).apply {
    setImageResource(res)
    imageTintList = ColorStateList.valueOf(color)
    layoutParams = LinearLayout.LayoutParams(dp(sizeDp), dp(sizeDp))
}

fun lp(w: Int, h: Int, gravity: Int = Gravity.NO_GRAVITY) = FrameLayout.LayoutParams(w, h, gravity)
const val MATCH = ViewGroup.LayoutParams.MATCH_PARENT
const val WRAP = ViewGroup.LayoutParams.WRAP_CONTENT

fun animateValue(from: Float, to: Float, duration: Long, update: (Float) -> Unit): ValueAnimator =
    ValueAnimator.ofFloat(from, to).apply {
        this.duration = duration
        addUpdateListener { update(it.animatedValue as Float) }
        start()
    }

/** 颜色是否偏暗（决定状态栏图标深浅） */
fun isDarkColor(color: Int): Boolean {
    val l = 0.299 * Color.red(color) + 0.587 * Color.green(color) + 0.114 * Color.blue(color)
    return l < 150
}

fun formatTime(seconds: Double): String {
    if (!seconds.isFinite() || seconds < 0) return "0:00"
    val s = seconds.toLong()
    val h = s / 3600; val m = (s % 3600) / 60; val sec = s % 60
    return if (h > 0) String.format("%d:%02d:%02d", h, m, sec) else String.format("%d:%02d", m, sec)
}

/** 子视图位置全部由 onLayoutChildren 摆放的容器（网格、桌面图标） */
class ManualLayout(context: Context) : ViewGroup(context) {
    var onLayoutChildren: ((ManualLayout, Int, Int) -> Unit)? = null
    /** 给定宽度时需要的高度；null 表示撑满父视图 */
    var measureHeight: ((Int) -> Int)? = null

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec)
        val h = measureHeight?.invoke(w) ?: MeasureSpec.getSize(heightMeasureSpec)
        setMeasuredDimension(w, h)
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        onLayoutChildren?.invoke(this, r - l, b - t)
    }
}
