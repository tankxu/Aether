package com.tankxu.aether

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.os.SystemClock
import android.text.SpannableString
import android.text.Spanned
import android.text.style.AbsoluteSizeSpan
import android.text.style.ForegroundColorSpan
import android.view.Choreographer
import android.view.GestureDetector
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import org.json.JSONObject
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

data class MediaTrack(val index: Int, val label: String, val isOn: Boolean)

/** aether-player.js 上报的视频状态 */
data class PlayerState(
    var time: Double, val duration: Double, val isLive: Boolean, val seekableStart: Double, val seekableEnd: Double,
    val buffered: Double, val paused: Boolean, val ended: Boolean, var rate: Double, val videoWidth: Double, val videoHeight: Double,
    val textTracks: List<MediaTrack>, val audioTracks: List<MediaTrack>, val supportsPiP: Boolean,
) {
    val isPlaying get() = !paused && !ended

    /** 可拖动的时间范围；直播用 seekable 窗口 */
    val range: ClosedFloatingPointRange<Double>?
        get() = when {
            duration > 0 && duration.isFinite() -> 0.0..duration
            seekableEnd > seekableStart + 1 -> seekableStart..seekableEnd
            else -> null
        }

    companion object {
        fun from(o: JSONObject): PlayerState {
            fun n(k: String) = o.optDouble(k, 0.0).let { if (it.isNaN()) 0.0 else it }
            fun tracks(k: String): List<MediaTrack> {
                val arr = o.optJSONArray(k) ?: return emptyList()
                return (0 until arr.length()).map { i ->
                    val t = arr.getJSONObject(i)
                    MediaTrack(t.optInt("i", i), t.optString("label").ifEmpty { L("轨道 %d", i + 1) }, t.optBoolean("on"))
                }
            }
            return PlayerState(
                n("t"), n("d"), o.optBoolean("live"), n("ss"), n("se"), n("buf"), o.optBoolean("paused"), o.optBoolean("ended"),
                n("rate").takeIf { it > 0 } ?: 1.0, n("w"), n("h"), tracks("text"), tracks("audio"), o.optBoolean("pip"),
            )
        }
    }
}

sealed class PlayerCommand(val payload: JSONObject) {
    object Toggle : PlayerCommand(JSONObject().put("op", "toggle"))
    class SeekBy(v: Double) : PlayerCommand(JSONObject().put("op", "seekBy").put("v", v))
    class SeekTo(v: Double, fast: Boolean) : PlayerCommand(JSONObject().put("op", "seekTo").put("v", v).put("fast", fast))
    class Rate(v: Double) : PlayerCommand(JSONObject().put("op", "rate").put("v", v))
    class Text(i: Int) : PlayerCommand(JSONObject().put("op", "text").put("v", i))
    class Audio(i: Int) : PlayerCommand(JSONObject().put("op", "audio").put("v", i))
    object Exit : PlayerCommand(JSONObject().put("op", "exit"))
}

// MARK: - 进度条

/** 全屏播放的进度条：玻璃圆头轨道 + 进度圆点 + 上方悬浮的小行星 + 时间 */
class ProgressBarView(context: Context) : View(context) {
    enum class Mode { HIDDEN, MINIMAL, FULL }

    var onScrub: ((Int, Double) -> Unit)? = null // 0 开始 1 拖动 2 结束
    var onTap: ((Double) -> Unit)? = null
    var horizontalInset = 0f
    var trackCenterY = 0f

    private var played = 0.0
    private var buffered = 0.0
    private var mode = Mode.FULL
    private var scrubbing = false
    private var timeText: CharSequence = ""
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val text = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        textSize = dp(12f)
        typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
        setShadowLayer(dp(3f), 0f, 0f, Color.argb(190, 0, 0, 0))
    }
    private val rect = RectF()
    private val start = SystemClock.uptimeMillis()
    private var dragAbsolute = false
    private var dragStart = 0.0
    private var downX = 0f
    private var moved = false

    fun set(played: Double, buffered: Double) {
        this.played = played.coerceIn(0.0, 1.0)
        this.buffered = buffered.coerceIn(0.0, 1.0)
        invalidate()
    }

    fun setTime(current: Double, total: Double?, live: Boolean) {
        timeText = if (live && total == null) L("直播") else formatTime(current) + (total?.let { " / " + formatTime(it) } ?: "")
        invalidate()
    }

    fun setMode(m: Mode) { mode = m; invalidate() }

    private val trackWidth get() = max(width - horizontalInset * 2, 1f)

    override fun onDraw(canvas: Canvas) {
        val full = mode == Mode.FULL || scrubbing
        val x0 = horizontalInset
        val w = trackWidth
        val px = x0 + w * played.toFloat()
        if (!full) {
            if (mode == Mode.MINIMAL) {
                paint.color = Color.argb(115, 255, 255, 255)
                rect.set(x0, trackCenterY - dp(1f), px, trackCenterY + dp(1f))
                canvas.drawRoundRect(rect, dp(1f), dp(1f), paint)
            }
            return
        }
        val h = dp(if (scrubbing) 10f else 6f)
        val y = trackCenterY - h / 2
        // 玻璃轨道
        rect.set(x0, y, x0 + w, y + h)
        paint.color = Color.argb(70, 40, 40, 44)
        canvas.drawRoundRect(rect, h / 2, h / 2, paint)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = 1f
        paint.color = Color.argb(70, 255, 255, 255)
        canvas.drawRoundRect(rect, h / 2, h / 2, paint)
        paint.style = Paint.Style.FILL
        val inner = 1f
        val ih = h - inner * 2
        paint.color = Color.argb(41, 255, 255, 255)
        rect.set(x0 + inner, y + inner, x0 + inner + max(ih, (w - inner * 2) * buffered.toFloat()), y + inner + ih)
        canvas.drawRoundRect(rect, ih / 2, ih / 2, paint)
        paint.color = Color.argb(128, 255, 255, 255)
        rect.set(x0 + inner, y + inner, x0 + inner + max(ih, (w - inner * 2) * played.toFloat()), y + inner + ih)
        canvas.drawRoundRect(rect, ih / 2, ih / 2, paint)
        // 进度圆点
        val knob = dp(if (scrubbing) 6.5f else 4.5f)
        paint.setShadowLayer(dp(4f), 0f, 0f, Color.rgb(153, 128, 255))
        paint.color = Color.argb(191, 255, 255, 255)
        canvas.drawCircle(px, trackCenterY, knob, paint)
        paint.clearShadowLayer()
        // 小行星：悬浮在圆点上方、缓慢自转的行星环
        val py = trackCenterY - dp(if (scrubbing) 27f else 21f)
        val s = if (scrubbing) 1.25f else 1f
        drawPlanet(canvas, px, py, s)
        // 时间放在小行星旁边，默认右侧，靠近右边缘换到左侧
        val tw = text.measureText(timeText.toString())
        val gap = dp(13f)
        var lx = px + gap
        if (lx + tw > width - horizontalInset - dp(6f)) lx = px - gap - tw
        lx = max(lx, dp(6f))
        canvas.drawText(timeText.toString(), lx, py + text.textSize * 0.35f, text)
        postInvalidateOnAnimation()
    }

    private fun drawPlanet(canvas: Canvas, cx: Float, cy: Float, scale: Float) {
        val r = dp(5f) * scale
        val t = (SystemClock.uptimeMillis() - start) / 1000f
        canvas.save()
        canvas.translate(cx, cy)
        // 后半圈行星环
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = dp(1.3f) * scale
        paint.color = Color.argb(200, 230, 210, 255)
        canvas.save()
        canvas.rotate(-18f + 6f * kotlin.math.sin(t * 0.8f))
        rect.set(-r * 2f, -r * 0.55f, r * 2f, r * 0.55f)
        canvas.drawArc(rect, 180f, 180f, false, paint)
        canvas.restore()
        paint.style = Paint.Style.FILL
        paint.shader = android.graphics.RadialGradient(-r * 0.35f, -r * 0.4f, r * 1.4f, Color.rgb(200, 190, 255), Color.rgb(70, 60, 150), android.graphics.Shader.TileMode.CLAMP)
        canvas.drawCircle(0f, 0f, r, paint)
        paint.shader = null
        paint.style = Paint.Style.STROKE
        canvas.save()
        canvas.rotate(-18f + 6f * kotlin.math.sin(t * 0.8f))
        canvas.drawArc(rect, 0f, 180f, false, paint)
        canvas.restore()
        paint.style = Paint.Style.FILL
        canvas.restore()
    }

    private fun fraction(x: Float) = ((x - horizontalInset) / trackWidth).toDouble().coerceIn(0.0, 1.0)

    /** 拖动：默认相对位移；只有按下时正好在进度点附近，才跟随手指走绝对位置 */
    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = e.x
                moved = false
                parent.requestDisallowInterceptTouchEvent(true)
            }
            MotionEvent.ACTION_MOVE -> {
                if (!moved && abs(e.x - downX) > dp(6f)) {
                    moved = true
                    val playheadX = horizontalInset + trackWidth * played.toFloat()
                    dragAbsolute = abs(downX - playheadX) <= dp(26f)
                    dragStart = played
                    scrubbing = true
                    onScrub?.invoke(0, current(e.x))
                }
                if (moved) onScrub?.invoke(1, current(e.x))
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                if (moved) {
                    scrubbing = false
                    onScrub?.invoke(2, current(e.x))
                } else if (e.actionMasked == MotionEvent.ACTION_UP) onTap?.invoke(fraction(e.x))
                invalidate()
            }
        }
        return true
    }

    private fun current(x: Float): Double =
        if (dragAbsolute) fraction(x) else (dragStart + (x - downX) / trackWidth).coerceIn(0.0, 1.0)
}

// MARK: - 控制列

/** 竖排在屏幕一侧的控制列：顶部退出，中间 快退10s / 播放暂停 / 快进10s，底部菜单。每个按钮是独立的深色玻璃圆 */
class ControlRailView(context: Context) : FrameLayout(context) {
    var onExit: (() -> Unit)? = null
    var onSeek: ((Double) -> Unit)? = null
    var onToggle: (() -> Unit)? = null
    var onMenu: ((View) -> Unit)? = null

    private val exitButton = GlassButton(context, R.drawable.ic_exit_fs, 44, 18, clear = true)
    private val backButton = GlassButton(context, R.drawable.ic_replay10, 50, 24, clear = true)
    private val playButton = GlassButton(context, R.drawable.ic_pause, 58, 30, clear = true)
    private val forwardButton = GlassButton(context, R.drawable.ic_forward10, 50, 24, clear = true)
    val menuButton = GlassButton(context, R.drawable.ic_more, 44, 20, clear = true)
    private val center = LinearLayout(context)
    private var playing = true

    init {
        exitButton.setOnClickListener { onExit?.invoke() }
        backButton.setOnClickListener { haptic(); onSeek?.invoke(-10.0); spin(backButton, -30f) }
        forwardButton.setOnClickListener { haptic(); onSeek?.invoke(10.0); spin(forwardButton, 30f) }
        playButton.setOnClickListener { haptic(); onToggle?.invoke() }
        menuButton.setOnClickListener { onMenu?.invoke(it) }
        center.orientation = LinearLayout.VERTICAL
        center.gravity = Gravity.CENTER_HORIZONTAL
        for ((i, b) in listOf(backButton, playButton, forwardButton).withIndex()) {
            center.addView(b, LinearLayout.LayoutParams(dp(b.sizeDp), dp(b.sizeDp)).apply { if (i > 0) topMargin = dp(16) })
        }
        addView(exitButton, LayoutParams(dp(44), dp(44), Gravity.TOP or Gravity.CENTER_HORIZONTAL))
        addView(center, LayoutParams(WRAP, WRAP, Gravity.CENTER))
        addView(menuButton, LayoutParams(dp(44), dp(44), Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL))
    }

    fun setPlaying(p: Boolean) {
        if (p == playing) return
        playing = p
        playButton.setIcon(if (p) R.drawable.ic_pause else R.drawable.ic_play)
    }

    fun setHasSubtitles(has: Boolean) = menuButton.setIcon(if (has) R.drawable.ic_captions else R.drawable.ic_more)

    private fun spin(v: View, angle: Float) {
        v.animate().rotation(angle).setDuration(120).withEndAction {
            v.animate().rotation(0f).setDuration(250).setInterpolator(android.view.animation.OvershootInterpolator(3f)).start()
        }.start()
    }
}

// MARK: - 全屏视频的原生控制层

/** 盖在 WebView 上并吃掉所有触摸（网页自带控件不会被误触）。本身完全透明：只有侧边控制列和贴底进度条，没有任何蒙版 */
@SuppressLint("ViewConstructor")
class PlayerOverlayView(context: Context, private val host: ViewGroup) : FrameLayout(context) {
    var onCommand: ((PlayerCommand) -> Unit)? = null
    var onExit: (() -> Unit)? = null
    var onPiP: (() -> Unit)? = null
    var onRotate: (() -> Unit)? = null
    var onDismissDrag: ((Float) -> Unit)? = null
    var onDismissEnd: ((Boolean) -> Unit)? = null
    var insets = android.graphics.Rect()

    var state: PlayerState? = null
        private set
    private var stamp = 0L
    private val rail = ControlRailView(context)
    private val progress = ProgressBarView(context)
    private val pipButton = GlassButton(context, R.drawable.ic_pip, 44, 20, clear = true)
    private val boostHint = TextView(context)
    private var controlsVisible = true
    private var side = Prefs.railSide
    private var scrubbing = false
    private var scrubTime = 0.0
    private var lastScrubSeek = 0L
    private var rateBeforeBoost: Double? = null
    private val hideTask = Runnable { setControls(false) }
    private var dismissing = false
    private var downX = 0f
    private var downY = 0f
    private var railDragStartX = 0f
    private var railDragging = false
    private val frame = Choreographer.FrameCallback { tick(); scheduleFrame() }
    private var attached = false

    init {
        isClickable = true
        rail.onExit = { onExit?.invoke() }
        rail.onSeek = { seek(it) }
        rail.onToggle = { send(PlayerCommand.Toggle); poke() }
        rail.onMenu = { showMenu(it) }
        pipButton.setOnClickListener { onPiP?.invoke() }
        progress.onScrub = { phase, f -> scrub(phase, f) }
        progress.onTap = { f -> progressTapped(f) }
        boostHint.text = "2× ▸▸"
        boostHint.setTextColor(Color.WHITE)
        boostHint.textSize = 14f
        boostHint.setTypeface(boostHint.typeface, Typeface.BOLD)
        boostHint.setPadding(dp(14), dp(7), dp(14), dp(7))
        boostHint.background = GlassDrawable(true, clear = true)
        boostHint.alpha = 0f
        addView(progress)
        addView(rail)
        addView(pipButton)
        addView(boostHint, LayoutParams(WRAP, WRAP))
        pipButton.visibility = if (android.os.Build.VERSION.SDK_INT >= 26) View.VISIBLE else View.GONE
    }

    override fun onAttachedToWindow() { super.onAttachedToWindow(); attached = true; scheduleFrame() }
    override fun onDetachedFromWindow() { super.onDetachedFromWindow(); attached = false; removeCallbacks(hideTask) }
    private fun scheduleFrame() { if (attached) Choreographer.getInstance().postFrameCallback(frame) }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val w = r - l
        val h = b - t
        val line = max(insets.bottom, dp(12)) + dp(6)
        val trackCenterY = dp(70)
        progress.trackCenterY = trackCenterY.toFloat()
        val notch = max(insets.left, insets.right)
        progress.horizontalInset = (if (notch > 0) notch + dp(6) else dp(32)).toFloat()
        progress.layout(0, h - line - trackCenterY, w, h - line + dp(10))
        val width = dp(60)
        val top = max(insets.top, dp(10)) + dp(4)
        val bottom = line + dp(78)
        val x = if (side == Side.LEFT) max(insets.left, dp(8)) else w - max(insets.right, dp(8)) - width
        rail.measure(MeasureSpec.makeMeasureSpec(width, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(h - top - bottom, MeasureSpec.EXACTLY))
        val dx = if (railDragging) rail.translationX.toInt() else 0
        rail.layout(x, top, x + width, h - bottom)
        rail.translationX = if (railDragging) dx.toFloat() else 0f
        // 画中画放在控制列对面的上角，和退出按钮同一行
        val inset = (width - dp(44)) / 2
        val cx = if (side == Side.RIGHT) max(insets.left, dp(8)) + inset else w - max(insets.right, dp(8)) - inset - dp(44)
        pipButton.measure(MeasureSpec.makeMeasureSpec(dp(44), MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(dp(44), MeasureSpec.EXACTLY))
        pipButton.layout(cx, top, cx + dp(44), top + dp(44))
        boostHint.measure(MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED), MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED))
        val by = max(insets.top, dp(12)) + dp(28) - boostHint.measuredHeight / 2
        boostHint.layout((w - boostHint.measuredWidth) / 2, by, (w + boostHint.measuredWidth) / 2, by + boostHint.measuredHeight)
    }

    // 状态

    val isPlaying get() = state?.isPlaying ?: false

    fun update(s: PlayerState) {
        val wasPlaying = state?.isPlaying
        state = s
        stamp = SystemClock.uptimeMillis()
        rail.setPlaying(s.isPlaying)
        rail.setHasSubtitles(s.textTracks.isNotEmpty())
        progress.visibility = if (s.range == null) View.INVISIBLE else View.VISIBLE
        if (!s.isPlaying) {
            removeCallbacks(hideTask)
            if (!controlsVisible) setControls(true)
        } else if (wasPlaying != true) scheduleHide()
        tick()
    }

    /** 两次上报之间按播放速率插值，进度条才能连续走 */
    private val currentTime: Double
        get() {
            val s = state ?: return 0.0
            var t = s.time
            if (s.isPlaying) t += min((SystemClock.uptimeMillis() - stamp) / 1000.0, 1.0) * s.rate
            s.range?.let { t = t.coerceIn(it.start, it.endInclusive) }
            return t
        }

    private fun tick() {
        val s = state ?: return
        val t = if (scrubbing) scrubTime else currentTime
        val range = s.range ?: return
        val span = max(range.endInclusive - range.start, 0.001)
        progress.set((t - range.start) / span, (s.buffered - range.start) / span)
        progress.setTime(t, if (s.isLive) null else range.endInclusive, s.isLive)
    }

    // 显隐

    fun setControls(visible: Boolean) {
        controlsVisible = visible
        for (v in listOf(rail, pipButton)) {
            v.animate().alpha(if (visible) 1f else 0f).setDuration(200).start()
            v.isEnabled = visible
        }
        rail.visibility = View.VISIBLE
        progress.setMode(if (visible) ProgressBarView.Mode.FULL else if (Prefs.alwaysShowProgress) ProgressBarView.Mode.MINIMAL else ProgressBarView.Mode.HIDDEN)
        if (visible) scheduleHide() else removeCallbacks(hideTask)
    }

    /** 画中画里只留画面 */
    fun setPictureInPicture(pip: Boolean) {
        for (v in listOf(rail, pipButton, progress, boostHint)) v.visibility = if (pip) View.INVISIBLE else View.VISIBLE
        if (!pip) setControls(true)
    }

    private fun poke() { if (!controlsVisible) setControls(true) else scheduleHide() }

    private fun scheduleHide() {
        removeCallbacks(hideTask)
        if (!controlsVisible || state?.isPlaying == false || scrubbing || railDragging) return
        postDelayed(hideTask, 3000)
    }

    // 手势：点一下显隐、长按 2 倍速、往下拉退出、拖控制列换边

    private val detector = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
        override fun onSingleTapConfirmed(e: MotionEvent): Boolean { setControls(!controlsVisible); return true }
        override fun onDoubleTap(e: MotionEvent): Boolean {
            // 双击左右半屏：快退 / 快进 10 秒
            seek(if (e.x < width / 2) -10.0 else 10.0); return true
        }
        override fun onLongPress(e: MotionEvent) {
            val s = state ?: return
            if (!s.isPlaying || s.rate >= 1.99 || dismissing) return
            rateBeforeBoost = s.rate
            setRate(2.0)
            haptic(true)
            boostHint.translationY = -dp(8f)
            boostHint.animate().alpha(1f).translationY(0f).setDuration(250).start()
        }
    })

    private fun railContains(x: Float, y: Float): Boolean =
        rail.alpha > 0.1f && x >= rail.left && x <= rail.right && y >= rail.top && y <= rail.bottom

    override fun onInterceptTouchEvent(e: MotionEvent): Boolean {
        // 在控制列空白处按住横拖：换边
        if (e.actionMasked == MotionEvent.ACTION_DOWN) { downX = e.x; downY = e.y; railDragStartX = e.x }
        // 控件隐藏时整块画面都交给自己：点一下只唤出控件（进度条那里也是）
        if (!controlsVisible) return true
        if (e.actionMasked == MotionEvent.ACTION_MOVE && controlsVisible && railContains(downX, downY)) {
            if (abs(e.x - downX) > dp(16f) && abs(e.x - downX) > abs(e.y - downY)) { railDragging = true; removeCallbacks(hideTask); return true }
        }
        return false
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (railDragging) {
            when (e.actionMasked) {
                MotionEvent.ACTION_MOVE -> rail.translationX = e.x - railDragStartX
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    railDragging = false
                    val mid = rail.left + rail.width / 2 + rail.translationX
                    side = if (mid < width / 2) Side.LEFT else Side.RIGHT
                    Prefs.railSide = side
                    rail.translationX = 0f
                    requestLayout()
                    scheduleHide()
                }
            }
            return true
        }
        detector.onTouchEvent(e)
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> { downX = e.x; downY = e.y; dismissing = false }
            MotionEvent.ACTION_MOVE -> {
                val dy = e.y - downY
                if (!dismissing && rateBeforeBoost == null && dy > dp(14f) && dy > abs(e.x - downX) * 1.2f) {
                    dismissing = true
                    removeCallbacks(hideTask)
                }
                if (dismissing) {
                    val d = max(0f, dy)
                    onDismissDrag?.invoke(d)
                    alpha = max(0f, 1 - d / dp(160f))
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                rateBeforeBoost?.let { previous ->
                    rateBeforeBoost = null
                    setRate(previous)
                    boostHint.animate().alpha(0f).setDuration(250).start()
                }
                if (dismissing) {
                    dismissing = false
                    val commit = e.actionMasked == MotionEvent.ACTION_UP && e.y - downY > dp(120f)
                    if (!commit) { animate().alpha(1f).setDuration(250).start(); scheduleHide() }
                    onDismissEnd?.invoke(commit)
                }
            }
        }
        return true
    }

    private fun setRate(rate: Double) {
        send(PlayerCommand.Rate(rate))
        state?.let { it.time = currentTime; it.rate = rate; stamp = SystemClock.uptimeMillis() }
    }

    // 跳转

    private fun seek(delta: Double) {
        send(PlayerCommand.SeekBy(delta))
        state?.let { s ->
            s.time = currentTime + delta
            s.range?.let { s.time = s.time.coerceIn(it.start, it.endInclusive) }
            stamp = SystemClock.uptimeMillis()
        }
        poke()
    }

    private fun time(fraction: Double): Double? {
        val r = state?.range ?: return null
        return r.start + fraction * (r.endInclusive - r.start)
    }

    private fun scrub(phase: Int, fraction: Double) {
        val t = time(fraction) ?: return
        scrubTime = t
        if (phase == 0) {
            scrubbing = true
            if (!controlsVisible) setControls(true)
            removeCallbacks(hideTask)
        }
        if (phase < 2) {
            val now = SystemClock.uptimeMillis()
            if (now - lastScrubSeek > 120) { lastScrubSeek = now; send(PlayerCommand.SeekTo(t, true)) }
        } else {
            scrubbing = false
            send(PlayerCommand.SeekTo(t, false))
            state?.let { it.time = t; stamp = SystemClock.uptimeMillis() }
            scheduleHide()
        }
        tick()
    }

    private fun progressTapped(fraction: Double) {
        // 控件隐藏时点底边只唤出控件，不误跳转
        if (!controlsVisible) { setControls(true); return }
        val t = time(fraction) ?: return
        send(PlayerCommand.SeekTo(t, false))
        state?.let { it.time = t; stamp = SystemClock.uptimeMillis() }
        poke()
    }

    private fun send(c: PlayerCommand) = onCommand?.invoke(c)

    // 菜单（字幕 / 音轨 / 倍速 / 旋转）

    private val rates = listOf(0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0)

    private fun rateText(r: Double) = if (r == 1.0) L("正常") else (if (r % 1.0 == 0.0) r.toInt().toString() else r.toString()) + "×"

    private fun showMenu(anchor: View) {
        removeCallbacks(hideTask)
        val s = state ?: return
        val items = mutableListOf<MenuElement>()
        if (s.textTracks.isNotEmpty()) {
            val anyOn = s.textTracks.any { it.isOn }
            items.add(SubMenu(L("字幕"), R.drawable.ic_captions, s.textTracks.firstOrNull { it.isOn }?.label ?: L("关闭")) {
                listOf(MenuGroup(listOf(MenuAction(L("关闭"), checked = !anyOn) { send(PlayerCommand.Text(-1)) }) +
                    s.textTracks.map { t -> MenuAction(t.label, checked = t.isOn) { send(PlayerCommand.Text(t.index)) } }))
            })
        }
        if (s.audioTracks.size > 1) {
            items.add(SubMenu(L("音轨"), R.drawable.ic_audio) {
                listOf(MenuGroup(s.audioTracks.map { t -> MenuAction(t.label, checked = t.isOn) { send(PlayerCommand.Audio(t.index)) } }))
            })
        }
        items.add(SubMenu(L("播放速度"), R.drawable.ic_speed, rateText(s.rate)) {
            listOf(MenuGroup(rates.map { r -> MenuAction(rateText(r), checked = abs(s.rate - r) < 0.01) { setRate(r) } }))
        })
        if (!context.isTablet) items.add(MenuAction(L("旋转屏幕"), R.drawable.ic_rotate) { onRotate?.invoke() })
        items.add(MenuAction(L("常显进度条"), R.drawable.ic_minus, checked = Prefs.alwaysShowProgress) { Prefs.alwaysShowProgress = !Prefs.alwaysShowProgress })
        items.add(MenuAction(L("离开 App 时自动画中画"), R.drawable.ic_pip, checked = Prefs.autoPiP) { Prefs.autoPiP = !Prefs.autoPiP })
        // 菜单按钮在控制列底部：往上展开
        GlassMenu.show(host, anchor, listOf(MenuGroup(items)), upward = true, dark = true)
        postDelayed({ scheduleHide() }, 4000)
    }
}
