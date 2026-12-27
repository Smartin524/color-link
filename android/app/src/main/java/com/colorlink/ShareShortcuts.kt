package com.colorlink

import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon

private const val TAG = "ColorLink.Shortcuts"

/** 快捷方式 ID 只使用设备身份。备注和系统名均可变，不参与路由。 */
object ShareShortcuts {
    private const val PREFIX = "device:"
    private const val MAX = 4
    private const val KEY = "recentComputerIds"
    private const val CATEGORY = "com.colorlink.category.SEND_TO_COMPUTER"

    fun idOf(shortcut: String) = shortcut.takeIf { it.startsWith(PREFIX) }?.removePrefix(PREFIX)

    private fun known(ctx: Context) = Prefs.sp(ctx).getString(KEY, null)?.split(',').orEmpty()

    fun label(ctx: Context, id: String) = Prefs.alias(ctx, id) ?: Prefs.sp(ctx).getString("systemName.$id", null)

    fun publish(ctx: Context) {
        runCatching { push(ctx, ctx.getSystemService(ShortcutManager::class.java), known(ctx)) }
            .onFailure { AppLog.w(TAG, "发布分享直达失败", it) }
    }

    /** 只把新连接的电脑提前，断开其他电脑不影响排序。由 LinkCore 的单线程队列调用。 */
    fun remember(ctx: Context, connected: List<Computer>, added: Set<String>, force: Boolean = false) {
        val old = known(ctx)
        val now = (connected.asReversed().map { it.id }.filter { it in added } + old).distinct().take(MAX)
        val prefs = Prefs.sp(ctx)
        if (!force && now == old && connected.all { prefs.getString("systemName.${it.id}", null) == it.systemName }) return
        val editor = prefs.edit().putString(KEY, now.joinToString(","))
        connected.forEach { editor.putString("systemName.${it.id}", it.systemName) }
        editor.apply()
        runCatching {
            val sm = ctx.getSystemService(ShortcutManager::class.java)
            val dropped = (old - now.toSet()).map { PREFIX + it }
            if (dropped.isNotEmpty()) sm.removeLongLivedShortcuts(dropped)
            push(ctx, sm, now)
        }.onFailure { AppLog.w(TAG, "更新分享直达失败", it) }
    }

    private fun push(ctx: Context, sm: ShortcutManager, ids: List<String>) {
        ids.forEachIndexed { rank, id ->
            val name = label(ctx, id) ?: return@forEachIndexed
            sm.pushDynamicShortcut(
                ShortcutInfo.Builder(ctx, PREFIX + id)
                    .setShortLabel(name)
                    .setLongLabel("发送到 $name")
                    .setIcon(Icon.createWithResource(ctx, R.mipmap.ic_launcher))
                    .setCategories(setOf(CATEGORY))
                    .setLongLived(true)
                    .setRank(rank)
                    // 分享时系统会改用 share-target 打开 ShareActivity；从桌面长按图标点它就只是打开 ColorLink
                    .setIntent(Intent(ctx, MainActivity::class.java).setAction(Intent.ACTION_VIEW))
                    .build(),
            )
        }
    }

    /** 向系统报告快捷方式的使用情况 */
    fun used(ctx: Context, id: String) {
        runCatching { ctx.getSystemService(ShortcutManager::class.java).reportShortcutUsed(PREFIX + id) }
    }
}
