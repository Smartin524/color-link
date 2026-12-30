package com.colorlink

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface

private const val TAG = "ColorLink.Net"

/**
 * 连过电脑的网络。蓝牙唤醒只在这些网络里（或开着热点时）扫描：咖啡店、公司这类电脑不在的地方不扫，
 * 既省电，也免得长时间后台扫描让 ColorOS 把 ColorLink 当成耗电应用结束掉。
 *
 * 用「网段 + 网关 + DNS」认网络，不需要定位权限（读 Wi-Fi 名称要定位）。
 * 别处碰巧完全一样的话只是多扫一会儿，没有坏处。一个都没记过时照旧：有局域网就扫。
 */
object ComputerNetworks {
    private const val KEY = "computerNetworks"
    private const val MAX = 8

    private class Lan(val iface: String, val signature: String, val network: Int, val mask: Int)

    /**
     * 手机当前连着的 Wi-Fi。新版系统把自己开的热点也列成 Wi-Fi 网络，靠没有网关把它排除：
     * 热点每次开网段都不同，记下来没有用，还会把真正的网络挤掉
     */
    @Suppress("DEPRECATION")
    private fun wifiLans(ctx: Context): List<Lan> {
        val cm = ctx.getSystemService(ConnectivityManager::class.java)
        return cm.allNetworks.mapNotNull { n ->
            if (cm.getNetworkCapabilities(n)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) != true) return@mapNotNull null
            val lp = cm.getLinkProperties(n) ?: return@mapNotNull null
            val la = lp.linkAddresses.firstOrNull { it.address is Inet4Address } ?: return@mapNotNull null
            val mask = if (la.prefixLength == 0) 0 else -1 shl (32 - la.prefixLength)
            val network = toInt(la.address) and mask
            val gateway = lp.routes.firstOrNull { it.isDefaultRoute && it.gateway is Inet4Address }?.gateway?.hostAddress
                ?: return@mapNotNull null
            val dns = lp.dnsServers.filterIsInstance<Inet4Address>().mapNotNull { it.hostAddress }.sorted().joinToString(",")
            Lan(lp.interfaceName ?: "", "${toIp(network)}/${la.prefixLength}|$gateway|$dns", network, mask)
        }
    }

    /** 电脑刚连上：它所在的那个 Wi-Fi 记下来（Mac 连的是手机热点就不用记） */
    fun remember(ctx: Context) {
        val address = Prefs.recentComputers(ctx).firstOrNull()?.let { runCatching { InetAddress.getByName(it) }.getOrNull() } as? Inet4Address ?: return
        val lan = wifiLans(ctx).firstOrNull { (toInt(address) and it.mask) == it.network } ?: return
        val known = known(ctx)
        val updated = remembered(known, lan.signature)
        if (updated == known) return
        Prefs.sp(ctx).edit().putString(KEY, updated.joinToString("\n")).apply()
        if (lan.signature !in known) AppLog.i(TAG, "记住电脑所在的网络：${lan.signature}（共 ${updated.size} 个）")
    }

    /** 最近用的排在最后，满了先忘掉最久没用的 */
    fun remembered(known: List<String>, current: String) = (known - current + current).takeLast(MAX)

    /** 现在值不值得扫描蓝牙：在连过电脑的网络里，或者开着热点 */
    fun shouldScan(ctx: Context): Boolean {
        val known = known(ctx)
        if (known.isEmpty()) return hasLan()
        val lans = wifiLans(ctx)
        return lans.any { it.signature in known } || hotspotOn(lans.map { it.iface }.toSet())
    }

    private fun known(ctx: Context): List<String> = Prefs.sp(ctx).getString(KEY, null)?.lines().orEmpty()

    /** 除了连着的 Wi-Fi 之外还有局域网网卡，就是手机在开热点 */
    private fun hotspotOn(wifiIfaces: Set<String>): Boolean = runCatching {
        NetworkInterface.getNetworkInterfaces().toList().any { isLan(it) && it.name !in wifiIfaces }
    }.getOrDefault(false)

    private fun toInt(a: InetAddress) = a.address.fold(0) { acc, b -> (acc shl 8) or (b.toInt() and 0xFF) }

    private fun toIp(n: Int) = "${n ushr 24 and 0xFF}.${n ushr 16 and 0xFF}.${n ushr 8 and 0xFF}.${n and 0xFF}"
}
