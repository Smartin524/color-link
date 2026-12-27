package com.colorlink

import android.Manifest
import android.app.PendingIntent
import android.bluetooth.BluetoothManager
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.ParcelUuid

private const val TAG = "ColorLink.Ble"

/**
 * 蓝牙唤醒：把“扫描 Mac 的广播”这件事交给系统做。
 *
 * 用 PendingIntent 方式注册后，扫描由系统（通常是蓝牙芯片的硬件过滤器）执行，
 * 我们的进程死了也照样有效；扫到 Mac 时系统发广播给 WakeReceiver，把 App 拉起来。
 *
 * 没用 CompanionDeviceManager：它按蓝牙地址识别设备，而 Mac 广播用的是会定期变化的随机地址。
 * 这里按服务 UUID 过滤，不受地址变化影响。
 *
 * 只在「没连着 Mac、且在连过 Mac 的网络里或开着热点」时扫描（update 决定，见 ComputerNetworks）：
 * 连着时扫到也没用；Mac 不在的网络（咖啡店、公司）和没有局域网时，扫到也连不上。
 * 系统会把整块蓝牙芯片的耗电按扫描时长分摊给各个 App，常开扫描在电池设置里会显得 ColorLink 很耗电。
 */
object BleWake {
    const val ACTION = "com.colorlink.BLE_WAKE"

    /** 与 Mac 端 BLEBeacon.serviceUUID 保持一致。 */
    val SERVICE_UUID: ParcelUuid = ParcelUuid.fromString("7A1C3F0E-5B2D-4E8A-9C61-3D4F2B8E9A10")

    fun hasPermission(ctx: Context) = ctx.checkSelfPermission(Manifest.permission.BLUETOOTH_SCAN) == PackageManager.PERMISSION_GRANTED

    /** 当前是否在扫描（本进程里的记录；进程刚启动时未知） */
    private var scanning: Boolean? = null

    /** 按当前状态开 / 关扫描：没连着 Mac 且有局域网时才扫。状态变化时随时调用 */
    fun update(ctx: Context) {
        val want = Prefs.connectionEnabled(ctx) && EventBus.count == 0 && ComputerNetworks.shouldScan(ctx)
        if (want == scanning) return
        if (want) register(ctx) else unregister(ctx)
    }

    private fun unregister(ctx: Context) {
        try {
            val scanner = ctx.getSystemService(BluetoothManager::class.java)?.adapter?.bluetoothLeScanner
            scanner?.stopScan(pendingIntent(ctx))
            scanning = false
            AppLog.i(TAG, "蓝牙唤醒暂停（${if (EventBus.count > 0) "已连着电脑" else "不在连过电脑的网络里"}）")
        } catch (e: SecurityException) {
            AppLog.w(TAG, "停止蓝牙扫描失败", e)
        }
    }

    /** 重复调用没关系，系统会替换掉旧的。没注册成时 scanning 不变，下次 update 再试 */
    private fun register(ctx: Context) {
        if (!hasPermission(ctx)) {
            AppLog.i(TAG, "未授予蓝牙扫描权限，跳过蓝牙唤醒")
            return
        }
        val adapter = ctx.getSystemService(BluetoothManager::class.java)?.adapter ?: return
        val scanner = adapter.bluetoothLeScanner ?: return // 蓝牙关着

        // 支持硬件过滤时只在“出现 / 消失”各通知一次，否则每个广播包都会唤醒一次
        val callbackType = if (adapter.isOffloadedFilteringSupported) {
            ScanSettings.CALLBACK_TYPE_FIRST_MATCH or ScanSettings.CALLBACK_TYPE_MATCH_LOST
        } else {
            ScanSettings.CALLBACK_TYPE_ALL_MATCHES
        }
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_POWER)
            .setCallbackType(callbackType)
            .build()
        val filters = listOf(ScanFilter.Builder().setServiceUuid(SERVICE_UUID).build())

        try {
            val code = scanner.startScan(filters, settings, pendingIntent(ctx))
            AppLog.i(TAG, "蓝牙唤醒已注册（硬件过滤：${adapter.isOffloadedFilteringSupported}），结果 $code")
            scanning = code == 0
        } catch (e: SecurityException) {
            AppLog.w(TAG, "注册蓝牙唤醒失败", e)
        }
    }

    private fun pendingIntent(ctx: Context): PendingIntent = PendingIntent.getBroadcast(
        ctx,
        1,
        Intent(ctx, WakeReceiver::class.java).setAction(ACTION),
        // 必须可变：系统要往里面塞扫描结果
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE,
    )
}
