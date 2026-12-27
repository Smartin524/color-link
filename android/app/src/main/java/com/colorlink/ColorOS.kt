package com.colorlink

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * ColorOS 专项：读商品名、打开系统设置页、解释 App 被杀的原因。
 *
 * ColorOS 自己的「耗电管理」「自启动管理」「关联启动管理」页面要么没有导出，要么要求 OPPO 签名权限
 * （PKJ110，ColorOS 17 实测），第三方 App 打不开。所以只打开系统通用的设置页，再用文字引导。
 */
object ColorOS {

    /** 商品名，例如 "OPPO Find X8 Ultra"；读不到时为 null（工程型号见 Build.MODEL，例如 PKJ110）。 */
    val marketName: String? by lazy {
        prop("ro.vendor.oplus.market.name") ?: prop("ro.product.marketname") ?: prop("ro.oppo.market.name")
    }

    private fun prop(key: String): String? = try {
        Runtime.getRuntime().exec(arrayOf("getprop", key)).inputStream.bufferedReader()
            .use { it.readLine()?.trim() }
            ?.takeIf { it.isNotEmpty() }
    } catch (_: Exception) {
        null
    }

    // region 系统设置页

    /** 应用详情页。「耗电管理」里的允许后台运行、自启动、关联启动都能从这里进去，是最稳的入口。 */
    fun openAppDetails(ctx: Context) {
        start(ctx, Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${ctx.packageName}")))
    }

    fun openSettings(ctx: Context) {
        start(ctx, Intent(Settings.ACTION_SETTINGS))
    }

    /** 电池设置（关闭「睡眠待机优化」在这里）。 */
    fun openBatterySettings(ctx: Context) {
        if (!start(ctx, Intent(Intent.ACTION_POWER_USAGE_SUMMARY))) openSettings(ctx)
    }

    fun openWifiSettings(ctx: Context) {
        start(ctx, Intent(Settings.ACTION_WIFI_SETTINGS))
    }

    /** 不加 NEW_TASK：否则会复用设置已有的任务栈，可能直接显示上次停留的页面，按返回也回不到 ColorLink */
    private fun start(ctx: Context, intent: Intent): Boolean = try {
        ctx.startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        false
    }

    // endregion

    // region 被杀诊断

    /** 系统记录的最近几次进程退出，每次一行，写进日志用 */
    fun recentExits(ctx: Context, max: Int): List<String> {
        val time = SimpleDateFormat("MM-dd HH:mm", Locale.ROOT)
        return ctx.getSystemService(ActivityManager::class.java).getHistoricalProcessExitReasons(ctx.packageName, 0, max).map {
            // 死的时候正以前台服务运行：是被系统强杀的，不是正常回收
            val foreground = it.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND_SERVICE
            "${time.format(Date(it.timestamp))}：${describe(it.reason)}${if (foreground) "（当时在前台运行）" else ""} ${it.description.orEmpty()}"
        }
    }

    private fun describe(reason: Int) = when (reason) {
        ApplicationExitInfo.REASON_EXIT_SELF -> "App 自己退出"
        ApplicationExitInfo.REASON_SIGNALED -> "被系统发信号结束"
        ApplicationExitInfo.REASON_LOW_MEMORY -> "内存不足被回收"
        ApplicationExitInfo.REASON_CRASH, ApplicationExitInfo.REASON_CRASH_NATIVE -> "崩溃"
        ApplicationExitInfo.REASON_ANR -> "无响应（ANR）"
        ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "权限被修改"
        ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "资源占用过多被结束"
        ApplicationExitInfo.REASON_USER_REQUESTED -> "被强行停止或一键清理"
        ApplicationExitInfo.REASON_USER_STOPPED -> "用户被停止"
        ApplicationExitInfo.REASON_OTHER -> "系统其他原因（常见于厂商省电策略）"
        ApplicationExitInfo.REASON_FREEZER -> "被冻结后结束"
        ApplicationExitInfo.REASON_PACKAGE_STATE_CHANGE -> "应用状态变化"
        ApplicationExitInfo.REASON_PACKAGE_UPDATED -> "App 更新"
        else -> "未知原因（$reason）"
    }

    // endregion
}
