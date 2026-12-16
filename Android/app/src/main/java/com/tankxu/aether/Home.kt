package com.tankxu.aether

import android.annotation.SuppressLint
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.opengl.GLES30
import android.opengl.GLSurfaceView
import android.text.TextUtils
import android.view.Gravity
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.View
import android.view.ViewConfiguration
import android.view.animation.DecelerateInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import java.nio.ByteBuffer
import java.nio.ByteOrder
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

// MARK: - 首页动态背景（iOS 版 SpaceShader.metal 的 GLSL 移植）

class SpaceBackgroundView(context: Context) : GLSurfaceView(context) {
    /** 星球中心（像素，y 向下） */
    @Volatile var holeX = 0f
    @Volatile var holeY = 0f
    @Volatile var monochrome = false
    private val start = System.nanoTime()

    init {
        setEGLContextClientVersion(3)
        setRenderer(Renderer())
        renderMode = RENDERMODE_CONTINUOUSLY
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        // 半分辨率渲染，省电；画面本身是柔和的光晕，看不出差别
        holder.setFixedSize(max(1, w / 2), max(1, h / 2))
    }

    private inner class Renderer : GLSurfaceView.Renderer {
        private var program = 0
        private var w = 1
        private var h = 1
        private val quad = ByteBuffer.allocateDirect(8 * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()
            .put(floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)).also { it.position(0) }

        override fun onSurfaceCreated(gl: GL10?, config: EGLConfig?) {
            program = GLES30.glCreateProgram()
            GLES30.glAttachShader(program, compile(GLES30.GL_VERTEX_SHADER, VERTEX))
            GLES30.glAttachShader(program, compile(GLES30.GL_FRAGMENT_SHADER, FRAGMENT))
            GLES30.glLinkProgram(program)
        }

        override fun onSurfaceChanged(gl: GL10?, width: Int, height: Int) {
            w = width; h = height
            GLES30.glViewport(0, 0, width, height)
        }

        override fun onDrawFrame(gl: GL10?) {
            GLES30.glUseProgram(program)
            val viewW = max(1, this@SpaceBackgroundView.width).toFloat()
            val scale = w / viewW
            GLES30.glUniform2f(GLES30.glGetUniformLocation(program, "size"), w.toFloat(), h.toFloat())
            GLES30.glUniform2f(GLES30.glGetUniformLocation(program, "center"), holeX * scale, holeY * scale)
            val t = ((System.nanoTime() - start) / 1e9 % 3600).toFloat()
            GLES30.glUniform1f(GLES30.glGetUniformLocation(program, "time"), t)
            GLES30.glUniform1f(GLES30.glGetUniformLocation(program, "mono"), if (monochrome) 1f else 0f)
            val pos = GLES30.glGetAttribLocation(program, "aPos")
            GLES30.glEnableVertexAttribArray(pos)
            GLES30.glVertexAttribPointer(pos, 2, GLES30.GL_FLOAT, false, 0, quad)
            GLES30.glDrawArrays(GLES30.GL_TRIANGLE_STRIP, 0, 4)
        }

        private fun compile(type: Int, src: String): Int {
            val s = GLES30.glCreateShader(type)
            GLES30.glShaderSource(s, src)
            GLES30.glCompileShader(s)
            return s
        }
    }

    companion object {
        private const val VERTEX = """#version 300 es
in vec2 aPos;
void main() { gl_Position = vec4(aPos, 0.0, 1.0); }
"""
        private const val FRAGMENT = """#version 300 es
precision highp float;
uniform vec2 size;
uniform vec2 center;
uniform float time;
uniform float mono;
out vec4 fragColor;

float hash21(vec2 p) {
    p = fract(p * vec2(234.34, 435.345));
    p += dot(p, p + 34.23);
    return fract(p.x * p.y);
}
vec3 rainbow(float t) { return 0.5 + 0.5 * cos(6.28318 * (t + vec3(0.0, 0.33, 0.67))); }
float sat(float x) { return clamp(x, 0.0, 1.0); }
float gridLine(vec2 cell, float aa) {
    vec2 d = 0.5 - abs(fract(cell) - 0.5);
    float m = min(d.x, d.y);
    float core = 1.0 - smoothstep(0.0, aa * 1.4, m);
    float glow = exp(-m / max(aa * 5.0, 1e-4)) * 0.35;
    return (core + glow) * sat(1.25 - aa * 4.0);
}

void main() {
    vec2 pos = vec2(gl_FragCoord.x, size.y - gl_FragCoord.y);
    float s = size.x;
    vec2 uv = (pos - center) / s;
    float r = length(uv);
    float rp = 0.12;

    vec3 col = vec3(0.012, 0.010, 0.035);
    vec2 n1 = uv - vec2(-0.45, -0.75);
    vec2 n2 = uv - vec2(0.55, 0.9);
    col += 0.11 * rainbow(0.62 + uv.x * 0.3 + time * 0.012) * exp(-dot(n1, n1) * 2.6);
    col += 0.08 * rainbow(0.12 + uv.y * 0.2 - time * 0.01) * exp(-dot(n2, n2) * 2.2);

    vec2 sp = uv * 40.0;
    vec2 id = floor(sp);
    float h = hash21(id);
    if (h > 0.93) {
        vec2 o = vec2(hash21(id + 1.3), hash21(id + 7.1)) - 0.5;
        float d = length(fract(sp) - 0.5 - o * 0.6);
        float twinkle = 0.6 + 0.4 * sin(time * (1.0 + h * 3.0) + h * 40.0);
        col += vec3(0.9, 0.92, 1.0) * smoothstep(0.09, 0.0, d) * twinkle * (h - 0.93) * 14.0;
    }

    float horizonY = -0.6;
    float camH = 0.3;
    if (uv.y > horizonY + 0.004) {
        float depth = camH / (uv.y - horizonY);
        float depth0 = camH / (-horizonY);
        vec2 P = vec2(uv.x * depth, depth - depth0);
        float pr = length(P);
        float well = 0.24 / (pr + 0.11);
        float ang = time * 0.045 + well * 0.9;
        mat2 rot = mat2(cos(ang), sin(ang), -sin(ang), cos(ang));
        vec2 Q = rot * (P * (1.0 + well));
        float scale = 5.5;
        float aa = scale * (1.0 + well) * depth * (1.0 + depth / camH) / s;
        float line = gridLine(Q * scale, aa);
        float far = sat((uv.y - horizonY) * 5.0);
        float near = sat(1.7 - pr * 0.3);
        float ripple = 0.62 + 0.38 * sin(pr * 9.0 - time * 1.4);
        float glow = 0.32 + 1.5 * well;
        vec3 lc = rainbow(atan(P.y, P.x) / 6.28318 + 0.6 + time * 0.02 + pr * 0.15);
        col += lc * line * far * near * ripple * glow * 0.6;
    }

    col += vec3(0.48, 0.36, 1.0) * 0.35 * exp(-max(r - rp, 0.0) * 7.0);

    vec2 dp = vec2(uv.x, uv.y / 0.27);
    float rd = max(length(dp), 1e-4);
    float da = atan(dp.y, dp.x);
    float band = smoothstep(rp * 1.25, rp * 1.5, rd) * (1.0 - smoothstep(rp * 2.1, rp * 3.15, rd));
    float swirl = 0.55 + 0.45 * sin(da * 5.0 - time * 2.2 * rp / rd + log(rd) * 14.0);
    float doppler = 0.5 + 0.5 * cos(da + 0.5);
    vec3 ringCol = mix(vec3(1.0, 0.92, 0.75), rainbow(rd / rp * 0.22 + time * 0.03 + 0.05), sat((rd / rp - 1.3) * 0.6));
    vec3 belt = ringCol * band * swirl * (0.35 + 0.9 * doppler);
    bool front = dp.y > 0.0;

    float inside = smoothstep(rp, rp * 0.985, r);
    if (!front) col += belt * (1.0 - inside);
    if (inside > 0.0) {
        vec2 q = uv / rp;
        float nz = sqrt(max(0.0, 1.0 - dot(q, q)));
        vec3 n = vec3(q.x, q.y, nz);
        vec3 L = normalize(vec3(-0.55, -0.6, 0.6));
        float diff = max(dot(n, L), 0.0);
        vec3 base = mix(vec3(0.02, 0.022, 0.06), vec3(0.27, 0.29, 0.55), pow(diff, 1.4));
        base += vec3(1.0) * pow(max(dot(reflect(-L, n), vec3(0, 0, 1)), 0.0), 24.0) * 0.18;
        col = mix(col, base, inside);
    }
    float rimAng = atan(uv.y, uv.x);
    float lit = 0.3 + 0.7 * max(0.0, cos(rimAng + 2.35));
    col += rainbow(rimAng / 6.28318 + 0.55) * exp(-abs(r - rp) * 120.0) * 0.9 * lit;
    col += rainbow(rimAng / 6.28318 + 0.6) * exp(-max(r - rp, 0.0) * 30.0) * 0.25 * lit * step(rp, r);
    if (front) col += belt;

    vec2 v = (pos / size - 0.5) * vec2(1.0, size.y / size.x);
    col *= 1.0 - 0.45 * smoothstep(0.5, 1.4, length(v));
    if (mono > 0.5) {
        float l = dot(col, vec3(0.299, 0.587, 0.114));
        col = vec3(l) * vec3(0.92, 0.95, 1.0);
    }
    col = col / (1.0 + col * 0.35);
    fragColor = vec4(col, 1.0);
}
"""
    }
}

// MARK: - 标准 / 无痕切换

class ModeSwitch(context: Context) : FrameLayout(context) {
    var onChange: ((Boolean) -> Unit)? = null
    var isIncognito = false
        private set
    private val indicator = View(context)
    private val standard = segment(R.drawable.ic_globe, L("标准"))
    private val incognito = segment(R.drawable.ic_incognito, L("无痕"))

    init {
        background = GlassDrawable(true)
        elevation = dp(6f)
        roundOutline()
        indicator.background = android.graphics.drawable.GradientDrawable().apply {
            setColor(Color.argb(56, 255, 255, 255))
            cornerRadius = dp(19f)
        }
        addView(indicator)
        addView(standard)
        addView(incognito)
        standard.setOnClickListener { select(false) }
        incognito.setOnClickListener { select(true) }
        updateColors()
    }

    private fun segment(icon: Int, title: String): LinearLayout {
        val row = LinearLayout(context)
        row.orientation = LinearLayout.HORIZONTAL
        row.gravity = Gravity.CENTER
        row.addView(context.icon(icon, Color.WHITE, 16))
        val t = context.label(title, 14f, Color.WHITE, bold = true)
        t.maxLines = 1; t.ellipsize = TextUtils.TruncateAt.END
        row.addView(t, LinearLayout.LayoutParams(WRAP, WRAP).apply { marginStart = dp(5) })
        return row
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val inset = dp(4)
        val half = (r - l - inset * 2) / 2
        val h = b - t - inset * 2
        for ((i, v) in listOf(standard, incognito).withIndex()) {
            v.measure(MeasureSpec.makeMeasureSpec(half, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(h, MeasureSpec.EXACTLY))
            v.layout(inset + half * i, inset, inset + half * (i + 1), inset + h)
        }
        indicator.measure(MeasureSpec.makeMeasureSpec(half, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(h, MeasureSpec.EXACTLY))
        indicator.layout(inset, inset, inset + half, inset + h)
        indicator.translationX = if (isIncognito) half.toFloat() else 0f
    }

    fun setIncognito(value: Boolean, animated: Boolean) {
        isIncognito = value
        val half = (width - dp(8)) / 2f
        if (animated) indicator.animate().translationX(if (value) half else 0f).setDuration(320)
            .setInterpolator(android.view.animation.OvershootInterpolator(1.2f)).start()
        else indicator.translationX = if (value) half else 0f
        updateColors()
    }

    private fun select(value: Boolean) {
        if (value == isIncognito) return
        haptic()
        setIncognito(value, true)
        onChange?.invoke(value)
    }

    private fun updateColors() {
        standard.alpha = if (isIncognito) 0.55f else 1f
        incognito.alpha = if (isIncognito) 1f else 0.55f
    }
}

// MARK: - 个人资料头像

object Avatars {
    /** 预设头像：颜色 */
    val colors = intArrayOf(
        Color.rgb(94, 92, 230), Color.rgb(255, 159, 10), Color.rgb(48, 209, 88), Color.rgb(255, 55, 95),
        Color.rgb(100, 210, 255), Color.rgb(191, 90, 242), Color.rgb(255, 214, 10), Color.rgb(172, 142, 104),
    )

    fun bitmap(profile: Profile, sizePx: Int): Bitmap {
        val bmp = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        val p = Paint(Paint.ANTI_ALIAS_FLAG)
        p.color = colors[profile.avatar.mod(colors.size)]
        c.drawCircle(sizePx / 2f, sizePx / 2f, sizePx / 2f, p)
        p.color = Color.WHITE
        p.textSize = sizePx * 0.46f
        p.typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        p.textAlign = Paint.Align.CENTER
        val text = profile.name.trim().take(1).uppercase().ifEmpty { "·" }
        val fm = p.fontMetrics
        c.drawText(text, sizePx / 2f, sizePx / 2f - (fm.ascent + fm.descent) / 2, p)
        return bmp
    }
}

// MARK: - 首页

/**
 * 新标签页：实时渲染的星球 + 行星环 + 时空网格背景，始终深色。
 * 第 0 屏是首页（搜索），往左滑是收藏的网页。
 */
@SuppressLint("ViewConstructor")
class StartView(context: Context) : FrameLayout(context) {
    var onSearch: (() -> Unit)? = null
    var onHistory: (() -> Unit)? = null
    var onCreateApp: (() -> Unit)? = null
    var onModeChange: ((Boolean) -> Unit)? = null
    var onOpen: ((String) -> Unit)? = null
    var onProfileMenu: ((View) -> Unit)? = null
    var onAppMenu: ((View, WebApp) -> Unit)? = null

    val space = SpaceBackgroundView(context)
    private val pager = Pager(context)
    private val startPage = FrameLayout(context)
    private val titleLabel = TextView(context)
    private val noteLabel = TextView(context)
    private val search = LinearLayout(context)
    private val createButton = LinearLayout(context)
    private val historyButton = GlassButton(context, R.drawable.ic_history, 44, 20)
    private val profileButton = LinearLayout(context)
    private val profileAvatar = ImageView(context)
    private val profileName = TextView(context)
    val modeSwitch = ModeSwitch(context)
    private val dots = LinearLayout(context)
    private val appPages = mutableListOf<ManualLayout>()
    var insetTop = 0
    var insetBottom = 0
    private var incognito = false

    init {
        setBackgroundColor(Color.BLACK)
        addView(space, LayoutParams(MATCH, MATCH))
        addView(pager, LayoutParams(MATCH, MATCH))
        pager.addPage(startPage)
        pager.onScroll = { offset ->
            space.holeX = width / 2f - offset * width * 0.5f
            updateDots()
        }

        titleLabel.text = "Aether"
        titleLabel.textSize = 32f
        titleLabel.setTextColor(Color.WHITE)
        titleLabel.typeface = Typeface.create("sans-serif-rounded", Typeface.BOLD).takeIf { it != Typeface.DEFAULT } ?: Typeface.DEFAULT_BOLD
        titleLabel.setShadowLayer(dp(12f), 0f, 0f, Color.rgb(153, 102, 255))
        titleLabel.gravity = Gravity.CENTER
        noteLabel.textSize = 14f
        noteLabel.setTextColor(Color.argb(153, 255, 255, 255))
        noteLabel.gravity = Gravity.CENTER

        search.orientation = LinearLayout.HORIZONTAL
        search.gravity = Gravity.CENTER
        search.background = GlassDrawable(true)
        search.elevation = dp(6f)
        search.roundOutline()
        search.addView(context.icon(R.drawable.ic_search, Color.argb(191, 255, 255, 255), 18))
        search.addView(context.label(L("搜索或输入网址"), 16f, Color.argb(191, 255, 255, 255)), LinearLayout.LayoutParams(WRAP, WRAP).apply { marginStart = dp(8) })
        search.setOnClickListener { onSearch?.invoke() }
        pressFeedback(search)

        createButton.orientation = LinearLayout.HORIZONTAL
        createButton.gravity = Gravity.CENTER
        createButton.background = GlassDrawable(true)
        createButton.elevation = dp(6f)
        createButton.roundOutline()
        createButton.setPadding(dp(12), 0, dp(18), 0)
        createButton.addView(ImageView(context).apply { setImageResource(R.drawable.agent_mark); adjustViewBounds = true }, LinearLayout.LayoutParams(WRAP, dp(17)))
        createButton.addView(context.label(L("创建应用"), 15f, Color.WHITE, bold = true), LinearLayout.LayoutParams(WRAP, WRAP).apply { marginStart = dp(6) })
        createButton.setOnClickListener { onCreateApp?.invoke() }
        pressFeedback(createButton)

        historyButton.dark = true
        historyButton.setOnClickListener { onHistory?.invoke() }
        historyButton.contentDescription = L("历史记录")

        profileButton.orientation = LinearLayout.HORIZONTAL
        profileButton.gravity = Gravity.CENTER_VERTICAL
        profileButton.background = GlassDrawable(true)
        profileButton.elevation = dp(6f)
        profileButton.roundOutline()
        profileButton.setPadding(dp(6), 0, dp(6), 0)
        profileButton.addView(profileAvatar, LinearLayout.LayoutParams(dp(32), dp(32)))
        profileName.textSize = 15f
        profileName.setTextColor(Color.WHITE)
        profileName.setTypeface(profileName.typeface, Typeface.BOLD)
        profileName.maxLines = 1
        profileButton.addView(profileName, LinearLayout.LayoutParams(WRAP, WRAP).apply { marginStart = dp(8); marginEnd = dp(8) })
        profileButton.setOnClickListener { onProfileMenu?.invoke(it) }

        for (v in listOf(titleLabel, noteLabel, search, createButton, historyButton, profileButton)) startPage.addView(v)
        startPage.setOnClickListener { onSearch?.invoke() }

        dots.orientation = LinearLayout.HORIZONTAL
        dots.gravity = Gravity.CENTER
        addView(dots, LayoutParams(MATCH, dp(16)))
        addView(modeSwitch, LayoutParams(dp(272), dp(46)))
        modeSwitch.onChange = { onModeChange?.invoke(it) }
        AppLibrary.listeners.add { reloadApps() }
        ProfileStore.listeners.add { updateProfile() }
        setIncognito(false)
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        super.onLayout(changed, l, t, r, b)
        val w = r - l
        val h = b - t
        space.layout(0, 0, w, h)
        pager.layout(0, 0, w, h)
        // 星球在水平居中、高度 30% 处
        val heroY = (h * 0.3f).toInt()
        space.holeX = w / 2f - pager.offset * w * 0.5f
        space.holeY = heroY.toFloat()
        fun center(v: View, y: Int, width: Int? = null, height: Int? = null) {
            v.measure(
                if (width != null) MeasureSpec.makeMeasureSpec(width, MeasureSpec.EXACTLY) else MeasureSpec.makeMeasureSpec(w - dp(64), MeasureSpec.AT_MOST),
                if (height != null) MeasureSpec.makeMeasureSpec(height, MeasureSpec.EXACTLY) else MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED),
            )
            val x = (w - v.measuredWidth) / 2
            v.layout(x, y, x + v.measuredWidth, y + v.measuredHeight)
        }
        center(titleLabel, heroY + (w * 0.19f).toInt())
        center(noteLabel, titleLabel.bottom + dp(6))
        center(search, noteLabel.bottom + dp(30), dp(280), dp(50))
        createButton.measure(MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED), MeasureSpec.makeMeasureSpec(dp(42), MeasureSpec.EXACTLY))
        center(createButton, search.bottom + dp(14), createButton.measuredWidth, dp(42))
        val top = insetTop + dp(8)
        historyButton.measure(MeasureSpec.makeMeasureSpec(dp(44), MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(dp(44), MeasureSpec.EXACTLY))
        historyButton.layout(w - dp(16) - dp(44), top, w - dp(16), top + dp(44))
        profileButton.measure(MeasureSpec.makeMeasureSpec(w / 2, MeasureSpec.AT_MOST), MeasureSpec.makeMeasureSpec(dp(44), MeasureSpec.EXACTLY))
        profileButton.layout(dp(16), top, dp(16) + max(dp(44), profileButton.measuredWidth), top + dp(44))

        val switchY = h - insetBottom - dp(24) - dp(46)
        modeSwitch.layout((w - dp(272)) / 2, switchY, (w + dp(272)) / 2, switchY + dp(46))
        dots.layout(0, switchY - dp(26), w, switchY - dp(10))
        appsBottom = switchY - dp(34)
        for (p in appPages) p.requestLayout()
    }

    private var appsBottom = 0

    fun setIncognito(value: Boolean) {
        incognito = value
        modeSwitch.setIncognito(value, false)
        space.monochrome = value
        historyButton.visibility = if (value) View.GONE else View.VISIBLE
        // 无痕里不放：Studio 的登录要留在普通个人资料里
        createButton.visibility = if (value) View.GONE else View.VISIBLE
        profileButton.visibility = if (value) View.GONE else View.VISIBLE
        titleLabel.text = if (value) L("无痕浏览") else "Aether"
        noteLabel.text = if (value) L("无痕标签页不会保留浏览记录、Cookie 和网站数据。\n关闭所有无痕标签页后，这些数据会被清除。") else L("沉浸浏览 · 纯净无扰")
        pager.scrollToPage(0, false)
        reloadApps()
        updateProfile()
    }

    fun updateProfile() {
        val p = ProfileStore.current
        profileAvatar.setImageBitmap(Avatars.bitmap(p, dp(32)))
        // 只有一个个人资料时只显示头像
        profileName.text = p.name
        profileName.visibility = if (ProfileStore.profiles.size > 1) View.VISIBLE else View.GONE
        profileButton.setPadding(dp(6), 0, if (ProfileStore.profiles.size > 1) dp(6) else dp(6), 0)
        requestLayout()
    }

    /** 地址输入框弹出时隐藏，免得叠在一起 */
    fun setSearchHidden(hidden: Boolean) {
        for (v in listOf(search, createButton, modeSwitch, historyButton, profileButton, dots)) v.animate().alpha(if (hidden) 0f else 1f).setDuration(200).start()
    }

    fun reset() = pager.scrollToPage(0, false)

    override fun onVisibilityChanged(changedView: View, visibility: Int) {
        super.onVisibilityChanged(changedView, visibility)
        // 构造期间也可能被调到，这时 space 还没建好
        val space: SpaceBackgroundView? = this.space
        if (visibility == VISIBLE) space?.onResume() else space?.onPause()
    }

    // 收藏的网站（第 1 屏起）

    private fun gridSize(): Pair<Int, Int> {
        val w = width; val h = height
        if (!context.isTablet) return 4 to 5
        return if (w > h) 8 to 3 else 6 to 5
    }

    private fun reloadApps() {
        AppLibrary.ensureLoaded()
        val (cols, rows) = gridSize()
        val per = cols * rows
        val apps = if (incognito) emptyList() else AppLibrary.apps
        val pages = max(1, ceil(apps.size / per.toDouble()).toInt())
        while (pager.pageCount > 1) pager.removePage(pager.pageCount - 1)
        appPages.clear()
        if (incognito) { updateDots(); return }
        for (i in 0 until pages) {
            val page = ManualLayout(context)
            page.onLayoutChildren = { _, w, h -> layoutAppPage(page, w, h) }
            for (app in apps.drop(i * per).take(per)) page.addView(AppIconView(context, app).apply {
                setOnClickListener { onOpen?.invoke(app.url) }
                setOnLongClickListener { haptic(true); onAppMenu?.invoke(this, app); true }
            })
            // 每屏底部一个搜索框
            val bar = LinearLayout(context)
            bar.orientation = LinearLayout.HORIZONTAL
            bar.gravity = Gravity.CENTER
            bar.background = GlassDrawable(true)
            bar.roundOutline()
            bar.addView(context.icon(R.drawable.ic_search, Color.argb(191, 255, 255, 255), 16))
            bar.addView(context.label(L("搜索"), 15f, Color.argb(191, 255, 255, 255)), LinearLayout.LayoutParams(WRAP, WRAP).apply { marginStart = dp(6) })
            bar.setOnClickListener { onSearch?.invoke() }
            bar.tag = "search"
            page.addView(bar)
            appPages.add(page)
            pager.addPage(page)
        }
        requestLayout()
        updateDots()
    }

    private fun layoutAppPage(page: ManualLayout, w: Int, h: Int) {
        val bottom = if (appsBottom > 0) appsBottom else h - dp(100)
        val (cols, rows) = gridSize()
        val top = insetTop + dp(24)
        val searchH = dp(36)
        val gridBottom = bottom - searchH - dp(16)
        val cellW = min((w - dp(24)) / cols, dp(110))
        val cellH = min((gridBottom - top) / rows, dp(120))
        val startX = (w - cellW * cols) / 2
        run {
            var i = 0
            for (k in 0 until page.childCount) {
                val v = page.getChildAt(k)
                if (v.tag == "search") {
                    v.measure(MeasureSpec.makeMeasureSpec(dp(120), MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(searchH, MeasureSpec.EXACTLY))
                    v.layout((w - dp(120)) / 2, bottom - searchH - dp(6), (w + dp(120)) / 2, bottom - dp(6))
                    continue
                }
                val x = startX + (i % cols) * cellW
                val y = top + (i / cols) * cellH
                v.measure(MeasureSpec.makeMeasureSpec(cellW, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(cellH, MeasureSpec.EXACTLY))
                v.layout(x, y, x + cellW, y + cellH)
                i++
            }
        }
    }

    private fun updateDots() {
        val count = pager.pageCount
        if (dots.childCount != count) {
            dots.removeAllViews()
            for (i in 0 until count) {
                val d = View(context)
                d.background = android.graphics.drawable.GradientDrawable().apply { shape = android.graphics.drawable.GradientDrawable.OVAL; setColor(Color.WHITE) }
                d.setOnClickListener { pager.scrollToPage(i, true) }
                dots.addView(d, LinearLayout.LayoutParams(dp(7), dp(7)).apply { marginStart = dp(4); marginEnd = dp(4) })
            }
        }
        val current = pager.offset.roundToInt()
        for (i in 0 until dots.childCount) dots.getChildAt(i).alpha = if (i == current) 0.9f else 0.3f
        dots.visibility = if (count > 1) View.VISIBLE else View.INVISIBLE
    }
}

/** 桌面上的一个图标：圆角方块里的网站图标 + 名称 */
@SuppressLint("ViewConstructor")
class AppIconView(context: Context, val app: WebApp) : LinearLayout(context) {
    init {
        orientation = VERTICAL
        gravity = Gravity.CENTER_HORIZONTAL
        setPadding(0, dp(6), 0, 0)
        val size = if (context.isTablet) 68 else 60
        val tile = FrameLayout(context)
        tile.background = android.graphics.drawable.GradientDrawable().apply {
            cornerRadius = dp(size * 0.225f)
            setColor(Color.WHITE)
        }
        tile.elevation = dp(3f)
        tile.outlineProvider = android.view.ViewOutlineProvider.BACKGROUND
        tile.clipToOutline = true
        val icon = FaviconStore.get(app.url)
        if (icon != null && icon.width >= 96) {
            tile.addView(ImageView(context).apply { setImageBitmap(icon); scaleType = ImageView.ScaleType.CENTER_CROP }, FrameLayout.LayoutParams(MATCH, MATCH))
        } else if (icon != null) {
            tile.addView(ImageView(context).apply { setImageBitmap(icon) }, FrameLayout.LayoutParams(dp(size / 2), dp(size / 2), Gravity.CENTER))
        } else {
            val letter = (app.title.trim().firstOrNull() ?: '·').uppercaseChar().toString()
            val bg = Avatars.colors[abs(app.url.hashCode()).mod(Avatars.colors.size)]
            (tile.background as android.graphics.drawable.GradientDrawable).setColor(bg)
            tile.addView(context.label(letter, size * 0.4f, Color.WHITE, bold = true).apply { gravity = Gravity.CENTER }, FrameLayout.LayoutParams(MATCH, MATCH))
        }
        addView(tile, LayoutParams(dp(size), dp(size)))
        val name = context.label(app.title, 12f, Color.WHITE)
        name.maxLines = 1
        name.ellipsize = TextUtils.TruncateAt.END
        name.gravity = Gravity.CENTER
        name.setShadowLayer(dp(2f), 0f, dp(1f), Color.argb(120, 0, 0, 0))
        addView(name, LayoutParams(MATCH, WRAP).apply { topMargin = dp(6); marginStart = dp(4); marginEnd = dp(4) })
        pressFeedback(this)
    }
}

/** 横向分页容器：手指拖动、甩一下翻页 */
class Pager(context: Context) : FrameLayout(context) {
    var onScroll: ((Float) -> Unit)? = null
    private val pages = mutableListOf<View>()
    /** 以屏为单位的滚动位置 */
    var offset = 0f
        private set
    private var downX = 0f
    private var downY = 0f
    private var startOffset = 0f
    private var dragging = false
    private var tracker: VelocityTracker? = null
    private val slop = ViewConfiguration.get(context).scaledTouchSlop

    val pageCount get() = pages.size

    fun addPage(v: View) { pages.add(v); addView(v, LayoutParams(MATCH, MATCH)); applyOffset() }
    fun removePage(i: Int) { removeView(pages.removeAt(i)); offset = offset.coerceAtMost((pages.size - 1).toFloat()); applyOffset() }

    private fun applyOffset() {
        for ((i, p) in pages.withIndex()) p.translationX = (i - offset) * width
        onScroll?.invoke(offset)
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        applyOffset()
    }

    fun scrollToPage(i: Int, animated: Boolean) {
        val target = i.coerceIn(0, max(0, pages.size - 1)).toFloat()
        if (!animated) { offset = target; applyOffset(); return }
        animateValue(offset, target, 280) { offset = it; applyOffset() }.interpolator = DecelerateInterpolator(1.6f)
    }

    override fun onInterceptTouchEvent(e: MotionEvent): Boolean {
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> { downX = e.x; downY = e.y; startOffset = offset; dragging = false }
            MotionEvent.ACTION_MOVE -> {
                if (!dragging && abs(e.x - downX) > slop && abs(e.x - downX) > abs(e.y - downY) && pages.size > 1) {
                    dragging = true
                    tracker = VelocityTracker.obtain()
                    return true
                }
            }
        }
        return false
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(e: MotionEvent): Boolean {
        tracker?.addMovement(e)
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> { downX = e.x; startOffset = offset; return pages.size > 1 }
            MotionEvent.ACTION_MOVE -> {
                if (!dragging && abs(e.x - downX) > slop) { dragging = true; tracker = VelocityTracker.obtain() }
                if (dragging) {
                    var o = startOffset - (e.x - downX) / width
                    val maxO = (pages.size - 1).toFloat()
                    if (o < 0) o *= 0.3f else if (o > maxO) o = maxO + (o - maxO) * 0.3f
                    offset = o
                    applyOffset()
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                tracker?.computeCurrentVelocity(1000)
                val v = tracker?.xVelocity ?: 0f
                tracker?.recycle(); tracker = null
                var target = offset.roundToInt()
                if (abs(v) > dp(500f)) target = if (v < 0) ceil(offset).toInt() else kotlin.math.floor(offset).toInt()
                dragging = false
                scrollToPage(target, true)
            }
        }
        return true
    }
}
