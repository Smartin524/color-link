package com.colorlink

import android.Manifest
import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.Settings
import android.text.InputFilter
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.animation.PathInterpolator
import android.widget.CheckBox
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Switch
import android.widget.TextView
import android.widget.Toast

/**
 * 设置页：卡片式，只放状态和开关，不放说明文字（排查靠日志）。
 * - 展开：正中间是链环、名字和状态小灯；上划收起露出设置，在设置顶部下拉恢复
 * - 需要处理：只列出不满足的条件（权限给过一次就稳定，不必常驻），全部满足时整块隐藏
 * - 配对码：只在配对新电脑时需要，配对过之后收起
 * - 空闲保活开关、配对新电脑、取消所有配对
 */
class MainActivity : Activity() {

    private val handler = Handler(Looper.getMainLooper())
    private val tick = object : Runnable {
        override fun run() {
            refresh()
            handler.postDelayed(this, 1_000)
        }
    }

    private lateinit var statusDot: View
    private lateinit var logo: LinkLogoView
    private var logoConnected: Boolean? = null
    /** 浮在最上层的标志（链环 + 名字）：展开时在屏幕正中，收起时缩到顶部正中 */
    private lateinit var header: LinearLayout
    private lateinit var nameRow: View
    private lateinit var topBar: View
    private lateinit var scroll: ScrollView
    private var insetTop = 0
    private var insetBottom = 0
    /** 0 = 展开（大链环），1 = 收起（小链环在顶部，设置卡片可见） */
    private var collapse = 0f
    private var collapseAnimator: ValueAnimator? = null
    private var touchDownY = 0f
    /** 这次触摸还能触发收起 / 展开（每次按下只触发一次） */
    private var swipeArmed = false
    private lateinit var connectionSwitch: Switch
    private lateinit var keepAliveSwitch: Switch
    private lateinit var connectionRow: SettingsRow
    private lateinit var openSettings: View
    private lateinit var closeSettings: View
    private val deviceRows = mutableMapOf<String, SettingsRow>()
    /** 首页链环下的连接状态或电脑名称 */
    private lateinit var computersLine: TextView
    /** 「已连接的电脑」：每台一行，名字、地址、连了多久 */
    private lateinit var computersCard: LinearLayout
    private var shownComputers: List<String>? = null
    private lateinit var codeText: TextView
    /** 运行条件：只显示不满足的项，全部满足时整块隐藏 */
    private enum class Group(val title: String) {
        ACCESS("应用权限"), SYSTEM("后台与网络"),
    }
    private val expanded = mutableSetOf<Group>()
    private class Condition(val key: String, val group: Group, val view: SettingsRow, val ok: () -> Boolean)
    private val conditions = mutableListOf<Condition>()
    private lateinit var conditionsCard: LinearLayout
    private var shownConditions: List<String>? = null
    private lateinit var codeCard: View
    private lateinit var pairDivider: View
    private lateinit var pairRow: SettingsRow
    private lateinit var forgetRow: SettingsRow
    private lateinit var forgetDivider: View
    /** 配对过之后配对码默认收起，点「配对新电脑」才显示 */
    private var showCode = false

    // 配色跟随日间 / 暗色，主色与链环标志一致。
    private val night by lazy {
        resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    }
    private val bg by lazy { if (night) Color.BLACK else 0xFFF2F3F5.toInt() }
    private val card by lazy { if (night) 0xFF1C1C1E.toInt() else Color.WHITE }
    private val primary by lazy { if (night) Color.WHITE else 0xFF111111.toInt() }
    private val secondary by lazy { if (night) 0xFFADB6C5.toInt() else 0xFF606978.toInt() }
    private val divider by lazy { if (night) 0xFF2C2C2E.toInt() else 0xFFE5E5EA.toInt() }
    private val accent by lazy {
        if (night) 0xFF82BBFF.toInt() else 0xFF0966DE.toInt()
    }
    private val green = 0xFF34C759.toInt()
    private val red = 0xFFFF453A.toInt()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        AppLog.init(this)
        if (savedInstanceState != null) {
            collapse = if (savedInstanceState.getBoolean("settingsVisible")) 1f else 0f
            showCode = savedInstanceState.getBoolean("showCode")
            val groups = savedInstanceState.getStringArray("openGroups").orEmpty()
            expanded.addAll(Group.entries.filter { it.name in groups })
        }
        actionBar?.hide()
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
        if (!night) {
            val light = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS
            window.insetsController?.setSystemBarsAppearance(light, light)
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), 0, dp(16), dp(24))
        }
        root.addView(connectionCard())
        computersCard = card(padding = 0)
        root.addView(computersCard)
        codeCard = codeCard()
        root.addView(codeCard)
        conditionsCard = conditionsCard()
        root.addView(conditionsCard)
        root.addView(settingsCard())

        scroll = ScrollView(this).apply {
            isVerticalScrollBarEnabled = false
            overScrollMode = View.OVER_SCROLL_NEVER
            addView(root)
        }
        topBar = View(this).apply {
            setBackgroundColor(bg)
            alpha = 0f
        }
        header = header().apply {
            alpha = 0f // 首次摆好位置前先隐藏，免得闪一下左上角
            addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> applyCollapse() }
        }
        val screen = FrameLayout(this).apply {
            setBackgroundColor(bg)
            addView(scroll)
            addView(topBar, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(56)))
            addView(header, FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT,
            ))
            openSettings = label("连接设置", 15f, secondary).apply {
                gravity = Gravity.CENTER
                minimumHeight = dp(56)
                minimumWidth = dp(116)
                setOnClickListener { animateCollapse(1f) }
            }
            closeSettings = arrow(90f, 48).apply {
                contentDescription = "返回首页"
                setOnClickListener { animateCollapse(0f) }
            }
            addView(openSettings, FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL))
            addView(closeSettings, FrameLayout.LayoutParams(dp(48), dp(48), Gravity.TOP or Gravity.START))
            // Android 15 起强制全面屏：内容避开状态栏和导航栏
            setOnApplyWindowInsetsListener { _, insets ->
                val bars = insets.getInsets(WindowInsets.Type.systemBars())
                (openSettings.layoutParams as FrameLayout.LayoutParams).bottomMargin = bars.bottom + dp(22)
                (closeSettings.layoutParams as FrameLayout.LayoutParams).topMargin = bars.top + dp(4)
                insetTop = bars.top
                insetBottom = bars.bottom
                scroll.setPadding(0, bars.top + dp(64), 0, bars.bottom)
                topBar.layoutParams = topBar.layoutParams.apply { height = bars.top + dp(56) }
                insets
            }
            addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> applyCollapse() }
        }
        // 开关、勾选框抢到焦点时 ScrollView 会自动滚过去；让容器先拿焦点
        root.isFocusableInTouchMode = true
        root.requestFocus()
        setContentView(screen)
        ConnectionControl.refresh(this)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putBoolean("settingsVisible", collapse >= 0.5f)
        outState.putBoolean("showCode", showCode)
        outState.putStringArray("openGroups", expanded.map { it.name }.toTypedArray())
        super.onSaveInstanceState(outState)
    }

    override fun onResume() {
        super.onResume()
        leavingForSettings = false
        handler.post(tick)
    }

    override fun onPause() {
        handler.removeCallbacks(tick)
        super.onPause()
    }

    /** 自己跳去系统设置页（开权限等）时为 true：这种离开要能按返回回来，不能把卡片清掉 */
    private var leavingForSettings = false

    override fun startActivity(intent: Intent?, options: Bundle?) {
        leavingForSettings = true
        super.startActivity(intent, options)
    }

    /**
     * 离开界面就把卡片从最近任务里清掉。excludeFromRecents 只在别的任务之后隐藏，
     * 从 ColorLink 直接打开多任务时卡片仍在，点「清除」会把整个 App 连同后台连接一起结束。
     * 后台连接在服务里，和这个界面无关。息屏、跳去设置页时不清，回来还能看到。
     */
    override fun onStop() {
        super.onStop()
        val interactive = getSystemService(PowerManager::class.java).isInteractive
        if (!isChangingConfigurations && !leavingForSettings && interactive && !isFinishing) {
            finishAndRemoveTask()
        }
    }

    // region 卡片

    /** 浮层标志：链环（不加底板，融在背景里）+ 名字和状态小灯 */
    private fun header() = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        gravity = Gravity.CENTER_HORIZONTAL
        logo = LinkLogoView(context).apply {
            layoutParams = LinearLayout.LayoutParams(dp(LOGO_DP), dp(LOGO_DP)).apply { bottomMargin = dp(8) }
        }
        addView(logo)
        nameRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            // 默认会跟随父容器（按图标宽度算）而被截断，明确按内容自适应
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            addView(label("ColorLink", 26f, primary, bold = true))
            statusDot = View(context).apply {
                layoutParams = LinearLayout.LayoutParams(dp(10), dp(10)).apply { marginStart = dp(10) }
            }
            addView(statusDot)
        }
        addView(nameRow)
        computersLine = label("", 14f, secondary).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            maxLines = 2
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                .apply { topMargin = dp(6) }
        }
        addView(computersLine)
    }

    /**
     * 按收起进度摆放：collapse = 0 时大标志在屏幕正中、设置在屏幕外；collapse = 1 时标志缩成 40dp 停在顶部正中，
     * 设置卡片升到顶部背景条下方。只改平移、缩放和透明度，不触发重新布局。
     */
    private fun applyCollapse() {
        val screenH = (scroll.parent as View).height
        if (screenH == 0 || header.width == 0) return
        val c = collapse
        val e = c * c * (3 - 2 * c)
        val collapsedLogo = dp(40).toFloat()
        val minScale = collapsedLogo / dp(LOGO_DP)
        val expandedTop = insetTop + (screenH - insetTop - insetBottom - header.height) / 2f
        val collapsedTop = insetTop + (dp(56) - collapsedLogo) / 2f

        header.alpha = 1f
        header.pivotX = header.width / 2f
        header.pivotY = 0f
        header.translationX = ((scroll.parent as View).width - header.width) / 2f
        header.translationY = expandedTop + (collapsedTop - expandedTop) * e
        val s = 1f + (minScale - 1f) * e
        header.scaleX = s
        header.scaleY = s
        nameRow.alpha = (1f - c * 2.5f).coerceIn(0f, 1f)
        computersLine.alpha = nameRow.alpha
        openSettings.alpha = nameRow.alpha
        openSettings.visibility = if (c < 0.4f) View.VISIBLE else View.INVISIBLE
        header.importantForAccessibility = if (c > 0.5f) View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS else View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        closeSettings.alpha = e
        closeSettings.visibility = if (c > 0.6f) View.VISIBLE else View.INVISIBLE
        topBar.alpha = ((c - 0.5f) / 0.5f).coerceIn(0f, 1f)
        // 设置从屏幕下方升上来
        scroll.translationY = (1f - e) * screenH * 0.6f
        scroll.alpha = ((c - 0.15f) / 0.6f).coerceIn(0f, 1f)
        scroll.visibility = if (c == 0f) View.INVISIBLE else View.VISIBLE
    }

    /** 收起 / 展开的过渡动画。期间把标志和设置交给 GPU 缓存成纹理，只做变换，不逐帧重绘，避免掉帧 */
    private fun animateCollapse(target: Float) {
        if (collapse == target && collapseAnimator?.isRunning != true) return
        collapseAnimator?.cancel()
        if (target == 0f) scroll.smoothScrollTo(0, 0)
        val layers = listOf(header, scroll)
        collapseAnimator = ValueAnimator.ofFloat(collapse, target).apply {
            duration = 420
            interpolator = PathInterpolator(0.2f, 0f, 0f, 1f)
            addUpdateListener {
                collapse = it.animatedValue as Float
                applyCollapse()
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationStart(a: Animator) {
                    layers.forEach { v -> v.setLayerType(View.LAYER_TYPE_HARDWARE, null) }
                    highRefreshRate(true)
                }

                override fun onAnimationEnd(a: Animator) {
                    layers.forEach { v -> v.setLayerType(View.LAYER_TYPE_NONE, null) }
                    highRefreshRate(false)
                }
            })
            start()
        }
    }

    /**
     * 动画期间请求屏幕最高刷新率（120Hz），结束后交还系统按场景自行调节，平时不额外耗电。
     * ColorOS 的「智能」刷新率在静止界面会降到 60Hz 甚至更低，不请求的话过渡动画可能只有 60 帧。
     */
    private fun highRefreshRate(on: Boolean) {
        val attrs = window.attributes
        attrs.preferredRefreshRate = if (on) display.supportedModes.maxOf { it.refreshRate } else 0f
        window.attributes = attrs
    }

    /** 展开时上划收起，收起后在设置列表顶部下拉展开：一对镜像手势，每次按下只触发一次 */
    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                touchDownY = ev.rawY
                swipeArmed = collapse == 0f || (collapse == 1f && scroll.scrollY == 0)
            }
            MotionEvent.ACTION_MOVE -> if (swipeArmed) {
                val dy = ev.rawY - touchDownY
                val target = when {
                    collapse == 0f && dy < -dp(48) -> 1f
                    collapse == 1f && dy > dp(72) -> 0f
                    else -> null
                }
                if (target != null) {
                    swipeArmed = false
                    animateCollapse(target)
                    // 取消子视图正在处理的触摸，免得同时触发点击或滚动
                    val cancel = MotionEvent.obtain(ev).apply { action = MotionEvent.ACTION_CANCEL }
                    super.dispatchTouchEvent(cancel)
                    cancel.recycle()
                    return true
                }
            }
        }
        return super.dispatchTouchEvent(ev)
    }

    private fun codeCard() = card().apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        addView(label("配对码", 16f, primary).apply {
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        })
        codeText = label("", 26f, primary, bold = true).apply {
            typeface = Typeface.create(Typeface.MONOSPACE, Typeface.BOLD)
            letterSpacing = 0.08f
            setSingleLine()
            setAutoSizeTextTypeUniformWithConfiguration(16, 26, 1, TypedValue.COMPLEX_UNIT_SP)
        }
        addView(codeText)
    }

    private fun conditionsCard() = card(padding = 0).apply {
        auto("media", "照片与视频", { MediaAccess.fullVisual(this@MainActivity) }) { requestRuntimePermissions() }
        auto("manageMedia", "媒体管理", { MediaStore.canManageMedia(this@MainActivity) }) {
            startActivity(Intent(Settings.ACTION_REQUEST_MANAGE_MEDIA, Uri.parse("package:$packageName")))
        }
        auto("listener", "通知使用权", { NotifyListener.enabled(this@MainActivity) }) {
            startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        }
        auto("battery", "忽略电池优化", { ignoringBattery() }) { requestIgnoreBattery() }
        auto("bluetooth", "蓝牙", { BleWake.hasPermission(this@MainActivity) }) { requestRuntimePermissions() }
        auto("live", "流体云", { LiveUpdate.canPromote(this@MainActivity) != false }) { Notifications.openSettings(this@MainActivity) }
        manual("background", "允许完全后台行为") { ColorOS.openAppDetails(this@MainActivity) }
        manual("autostart", "自启动与关联启动") {
            // 系统不让第三方直接打开这一页，只能打开设置首页再用文字引导
            ColorOS.openSettings(this@MainActivity)
            Toast.makeText(this@MainActivity, "应用 → 自启动管理 / 关联启动管理 → ColorLink", Toast.LENGTH_LONG).show()
        }
        manual("sleep", "关闭睡眠待机优化") { ColorOS.openBatterySettings(this@MainActivity) }
        manual("wifi", "WLAN 不自动切换流量") { ColorOS.openWifiSettings(this@MainActivity) }
    }

    /** 两个开关共用 Logo 蓝色，保留系统控件的交互与无障碍行为。 */
    private fun brandSwitch() = Switch(this).apply {
        val states = arrayOf(
            intArrayOf(-android.R.attr.state_enabled, android.R.attr.state_checked),
            intArrayOf(-android.R.attr.state_enabled),
            intArrayOf(android.R.attr.state_checked),
            intArrayOf(),
        )
        thumbTintList = ColorStateList(states, intArrayOf(
            0x66006DFF, 0x668E8E93, if (night) accent else 0xFF006DFF.toInt(), if (night) 0xFFAEAEB2.toInt() else Color.WHITE,
        ))
        trackTintList = ColorStateList(states, intArrayOf(
            0x33006DFF, 0x338E8E93, 0x66006DFF, if (night) 0xFF48484A.toInt() else 0xFFD1D1D6.toInt(),
        ))
    }

    private fun connectionCard() = card(padding = 0).apply {
        connectionSwitch = brandSwitch().apply {
            contentDescription = "连接电脑"
            isChecked = Prefs.connectionEnabled(context)
            setOnCheckedChangeListener { _, on ->
                if (on != Prefs.connectionEnabled(this@MainActivity)) {
                    ConnectionControl.setEnabled(this@MainActivity, on)
                    refresh()
                }
            }
        }
        connectionRow = SettingsRow(context, "连接电脑", connectionSwitch) { connectionSwitch.toggle() }
        addView(connectionRow)
    }

    private fun settingsCard() = card(padding = 0).apply {
        keepAliveSwitch = brandSwitch().apply {
            contentDescription = "空闲保活"
            isChecked = Prefs.keepAlive(this@MainActivity)
            setOnCheckedChangeListener { _, on ->
                Prefs.setKeepAlive(this@MainActivity, on)
                LinkService.refresh(this@MainActivity)
            }
        }
        addView(SettingsRow(context, "空闲保活", keepAliveSwitch) {
            if (keepAliveSwitch.isEnabled) keepAliveSwitch.toggle()
        })
        pairRow = SettingsRow(context, "配对新电脑") {
            showCode = !showCode
            refresh()
            if (showCode) scroll.post { scroll.smoothScrollTo(0, 0) }
        }
        pairRow.heading.setTextColor(accent)
        pairDivider = separator()
        addView(pairDivider)
        addView(pairRow)
        forgetDivider = separator()
        addView(forgetDivider)
        forgetRow = SettingsRow(context, "取消所有配对") {
            AlertDialog.Builder(this@MainActivity)
                .setTitle("取消所有电脑的配对？")
                .setMessage("所有电脑会立即断开，下次连接时需要重新配对。")
                .setNegativeButton("保留配对", null)
                .setPositiveButton("取消所有配对") { _, _ ->
                    LinkCore.stop()
                    Prefs.resetToken(this@MainActivity)
                    ConnectionControl.refresh(this@MainActivity)
                    showCode = false
                    refresh()
                }.show()
        }
        forgetRow.heading.setTextColor(if (night) 0xFFFF8F88.toInt() else 0xFFC6352F.toInt())
        addView(forgetRow)
    }

    // endregion

    // region 刷新

    private fun refresh() {
        val enabled = Prefs.connectionEnabled(this)
        connectionSwitch.isChecked = enabled
        keepAliveSwitch.isEnabled = enabled
        val computers = if (enabled) EventBus.computers() else emptyList()
        val connected = computers.isNotEmpty()
        val names = computers.map { it.name }
        val running = enabled && LinkCore.running
        statusDot.background = dot(if (connected) green else if (running || !enabled) secondary else red, size = 10)
        // 连上时链环长出并扣合；断开时解扣分开；没连接时是分开的灰色链环
        // 只在状态真正变化时播放一次；刚打开页面时直接显示当前状态
        if (connected != logoConnected) {
            val first = logoConnected == null
            logoConnected = connected
            when {
                first && connected -> logo.showConnected()
                first -> logo.showIdle()
                connected -> logo.playConnect()
                else -> logo.playDisconnect()
            }
        }
        statusDot.contentDescription = when {
            !enabled -> "连接已关闭"
            connected -> "已连接 ${names.joinToString("、")}"
            running -> "待命中"
            else -> "未运行"
        }
        val status = when {
            !enabled -> "连接已关闭"
            connected -> "已连接 ${names.size} 台电脑"
            running -> "等待电脑连接"
            else -> "服务未运行"
        }
        val separateLines = resources.configuration.run { fontScale > 1.3f || screenWidthDp < 360 }
        val separator = if (separateLines) "\n" else " · "
        connectionRow.describe(if (running) status + separator + "已运行 " + formatUptime(LinkCore.uptimeMillis) else status)
        val caption = if (names.isEmpty()) status else names.joinToString("  ·  ")
        if (computersLine.text != caption) computersLine.text = caption
        showComputers(computers)

        // 配对码：从没配对过就一直显示；配对过之后点「配对新电脑」才显示
        val code = Prefs.pairCode(this)
        val digits = getString(R.string.pair_code, code.take(3), code.drop(3))
        if (codeText.text != digits) codeText.text = digits
        val paired = Prefs.paired(this)
        codeCard.visibility = if (enabled && (!paired || showCode)) View.VISIBLE else View.GONE
        pairRow.visibility = if (paired && enabled) View.VISIBLE else View.GONE
        pairDivider.visibility = pairRow.visibility
        forgetRow.visibility = if (paired) View.VISIBLE else View.GONE
        forgetDivider.visibility = forgetRow.visibility
        val pairTitle = if (paired && showCode) "收起配对码" else "配对新电脑"
        if (pairRow.heading.text != pairTitle) pairRow.heading.text = pairTitle

        conditions.firstOrNull { it.key == "media" }?.view?.describe(
            if (granted(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)) "仅可访问部分照片" else "允许访问全部照片以自动同步"
        )
        showConditions(conditions.filter { enabled && !it.ok() })
    }

    /** 用户展开的组在从系统设置返回后保持展开，已完成的项目自动移除。 */
    private fun showConditions(pending: List<Condition>) {
        val keys = pending.map { it.key }
        if (keys == shownConditions) return
        shownConditions = keys
        conditionsCard.removeAllViews()
        conditionsCard.visibility = if (pending.isEmpty()) View.GONE else View.VISIBLE
        for ((group, items) in pending.groupBy { it.group }) {
            val open = group in expanded
            val count = label("${items.size} 项待处理", 14f, secondary)
            val end = LinearLayout(this).apply {
                gravity = Gravity.CENTER_VERTICAL
                addView(count)
                addView(arrow(if (open) -90f else 90f, 30))
            }
            val section = SettingsRow(this, group.title, end) {
                if (open) expanded.remove(group) else expanded.add(group)
                shownConditions = null
                refresh()
            }
            section.stateDescription = if (open) "已展开" else "已收起"
            if (conditionsCard.childCount > 0) conditionsCard.addView(separator())
            conditionsCard.addView(section)
            if (open) {
                if (group == Group.SYSTEM) conditionsCard.addView(label("点按前往设置，完成后勾选", 13f, secondary).apply {
                    setPadding(dp(18), 0, dp(18), dp(8))
                })
                for (item in items) {
                    conditionsCard.addView(separator())
                    conditionsCard.addView(item.view)
                }
            }
        }
    }

    // endregion

    // region 行与小部件

    private fun auto(key: String, title: String, ok: () -> Boolean, onClick: () -> Unit) {
        val row = SettingsRow(this, title, trailing = arrow(), action = onClick)
        conditions += Condition(key, Group.ACCESS, row, ok)
    }

    private fun manual(key: String, title: String, onClick: () -> Unit) {
        val box = CheckBox(this).apply {
            contentDescription = "已完成$title"
            buttonTintList = ColorStateList.valueOf(accent)
            setOnCheckedChangeListener { _, on -> Prefs.setConfirmed(this@MainActivity, key, on) }
        }
        val row = SettingsRow(this, title, trailing = box, action = onClick)
        conditions += Condition(key, Group.SYSTEM, row) { Prefs.confirmed(this, key) }
    }

    private fun showComputers(computers: List<Computer>) {
        computersCard.visibility = if (computers.isEmpty()) View.GONE else View.VISIBLE
        val keys = computers.map { "${it.id}/${it.systemName}/${it.name}" }
        if (keys != shownComputers) {
            shownComputers = keys
            computersCard.removeAllViews()
            deviceRows.clear()
            computers.forEach { computer ->
                if (deviceRows.isNotEmpty()) computersCard.addView(separator())
                val edit = label("备注", 14f, accent)
                val row = SettingsRow(this, computer.name, edit) { editAlias(computer) }
                deviceRows[computer.id] = row
                computersCard.addView(row)
            }
        }
        val now = System.currentTimeMillis()
        for (computer in computers) {
            val time = "已连 ${formatUptime(now - computer.since)}"
            deviceRows[computer.id]?.describe(listOfNotNull(computer.address, time).joinToString(" · "))
        }
    }

    private fun editAlias(computer: Computer) {
        val input = EditText(this).apply {
            setSingleLine()
            filters = arrayOf(InputFilter.LengthFilter(32))
            hint = computer.systemName
            setText(Prefs.alias(context, computer.id))
            selectAll()
        }
        fun save(alias: String?) {
            LinkCore.rename(computer, alias)
            refresh()
        }
        AlertDialog.Builder(this)
            .setTitle("电脑备注")
            .setMessage("系统名称：${computer.systemName}")
            .setView(LinearLayout(this).apply {
                setPadding(dp(22), dp(4), dp(22), 0)
                addView(input, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            })
            .setNegativeButton("取消", null)
            .setNeutralButton("恢复原名") { _, _ -> save(null) }
            .setPositiveButton("保存") { _, _ -> save(input.text.toString().trim().ifBlank { null }) }
            .show()
    }

    private fun arrow(angle: Float = 0f, size: Int = 24) = ImageView(this).apply {
        layoutParams = LinearLayout.LayoutParams(dp(size), dp(size))
        val inset = dp((size - 18) / 2)
        setPadding(inset, inset, inset, inset)
        setImageResource(R.drawable.ic_chevron)
        setColorFilter(secondary)
        rotation = angle
    }

    private fun card(padding: Int = 16) = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(dp(padding), dp(padding), dp(padding), dp(padding))
        background = GradientDrawable().apply {
            setColor(card)
            cornerRadius = dp(16).toFloat()
        }
        clipToOutline = true
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            .apply { bottomMargin = dp(16) }
    }

    private fun separator() = View(this).apply {
        setBackgroundColor(divider)
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 1).apply { marginStart = dp(18) }
    }

    private fun label(s: String, size: Float, color: Int, bold: Boolean = false) = TextView(this).apply {
        text = s
        textSize = size
        setTextColor(color)
        if (bold) setTypeface(typeface, Typeface.BOLD)
    }

    private fun dot(color: Int, size: Int) = GradientDrawable().apply {
        shape = GradientDrawable.OVAL
        setColor(color)
        setSize(dp(size), dp(size))
    }

    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()

    private fun formatUptime(ms: Long): String {
        val m = ms / 60_000
        return when {
            m < 1 -> "不足 1 分钟"
            m < 60 -> "$m 分钟"
            else -> "${m / 60} 小时 ${m % 60} 分钟"
        }
    }

    // endregion

    // region 权限

    private fun granted(p: String) = checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

    private fun ignoringBattery() = getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName)

    private fun requestRuntimePermissions() {
        requestPermissions(arrayOf(
            Manifest.permission.READ_MEDIA_IMAGES,
            Manifest.permission.READ_MEDIA_VIDEO,
            Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
            Manifest.permission.READ_MEDIA_AUDIO,
            Manifest.permission.POST_NOTIFICATIONS,
            Manifest.permission.BLUETOOTH_SCAN,
        ), 1)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        ConnectionControl.refresh(this)
        refresh()
    }

    @SuppressLint("BatteryLife")
    private fun requestIgnoreBattery() {
        startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName")))
    }

    // endregion

    private companion object {
        const val LOGO_DP = 140
    }
}
