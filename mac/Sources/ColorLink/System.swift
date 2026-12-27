import AppKit
import CoreBluetooth
import ServiceManagement
import UserNotifications

/// 开机自启（系统设置 → 通用 → 登录项）。默认打开，之后以用户在「⋯」菜单里的选择为准。
@MainActor
enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }

    /// 用户在菜单里的选择，没选过就是打开
    private static var wanted: Bool {
        get { UserDefaults.standard.object(forKey: "loginItemWanted") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "loginItemWanted") }
    }

    /// 每次启动检查一遍：重装 App 或系统更新后，系统里的登记可能会丢（状态变成 notFound），丢了就补上。
    /// 用户在菜单里关掉的，或者在系统设置里关掉的（requiresApproval / notRegistered），都不去动。
    static func restoreIfNeeded() {
        let status = SMAppService.mainApp.status
        AppLog.write("开机自启状态：\(enabled ? "已打开" : "未打开")（\(status.rawValue)）")
        let firstRun = !UserDefaults.standard.bool(forKey: "loginItemConfigured")
        UserDefaults.standard.set(true, forKey: "loginItemConfigured")
        guard wanted, !enabled, firstRun || status == .notFound else { return }
        apply(true)
    }

    static func set(_ on: Bool) {
        wanted = on
        apply(on)
    }

    private static func apply(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            AppLog.write("开机自启：\(on ? "打开" : "关闭")，状态 \(SMAppService.mainApp.status.rawValue)")
        } catch {
            AppLog.write("开机自启设置失败：\(error)")
        }
        // 被系统拦下、需要用户在「登录项」里允许时，直接把那一页打开
        if on, SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

/// 剪贴板。图片同时写 PNG 和 TIFF，微信、文档、Figma 等都能直接粘贴。
enum Clipboard {
    @discardableResult
    static func copyImage(at url: URL) -> Bool {
        copyImage(NSImage(contentsOf: url))
    }

    static func copyImage(_ image: NSImage?) -> Bool {
        guard let tiff = image?.tiffRepresentation else { return false }
        let item = NSPasteboardItem()
        item.setData(tiff, forType: .tiff)
        if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            item.setData(png, forType: .png)
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([item])
    }

    static func copyFiles(_ urls: [URL]) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects(urls as [NSURL])
    }

    @discardableResult
    static func copyText(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(text, forType: .string)
    }
}

/// macOS 原生通知。直接 `swift run`（没有 .app 包）时系统不允许发通知，自动跳过。
enum Notifier {
    private static let delegate = Delegate()

    static var available: Bool { Bundle.main.bundleIdentifier != nil && !LinkController.demo }

    static func setUp() {
        guard available else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // 只读取前台应用的可见窗口几何信息，不抓屏，也不轮询。
    @MainActor
    static func isFullScreen() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return false }
        let displays = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { return nil }
            return CGDisplayBounds(id)
        }
        return windows.contains { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == front.processIdentifier,
                  window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
            return displays.contains { frame.contains($0) }
        }
    }

    /// reveal：点通知时在 Finder 里显示这些文件
    @MainActor
    static func post(title: String, body: String, image: URL? = nil, reveal: [URL] = [], id: String = UUID().uuidString) {
        guard available else {
            print("[通知] \(title)：\(body)")
            return
        }
        let content = UNMutableNotificationContent()
        if isFullScreen() { content.interruptionLevel = .passive }
        content.title = title
        content.body = body
        if !reveal.isEmpty { content.userInfo = ["reveal": reveal.map(\.path)] }
        if let image {
            // 附件会被系统移走，所以先复制一份
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + image.pathExtension)
            if (try? FileManager.default.copyItem(at: image, to: tmp)) != nil,
               let att = try? UNNotificationAttachment(identifier: "image", url: tmp) {
                content.attachments = [att]
            }
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    private final class Delegate: NSObject, UNUserNotificationCenterDelegate {
        func userNotificationCenter(
            _ center: UNUserNotificationCenter,
            willPresent notification: UNNotification,
            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
        ) {
            let quiet = notification.request.content.interruptionLevel == .passive
            completionHandler(quiet ? [.list] : [.banner, .sound])
        }

        func userNotificationCenter(
            _ center: UNUserNotificationCenter,
            didReceive response: UNNotificationResponse,
            withCompletionHandler completionHandler: @escaping () -> Void
        ) {
            if let paths = response.notification.request.content.userInfo["reveal"] as? [String] {
                let urls = paths.map { URL(fileURLWithPath: $0) }
                DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            }
            completionHandler()
        }
    }
}

/// 持续广播一个固定的蓝牙服务 UUID，手机靠近时据此被系统唤醒。数据不走蓝牙。
final class BLEBeacon: NSObject, CBPeripheralManagerDelegate {
    /// 与安卓端 BleWake.SERVICE_UUID 保持一致
    static let serviceUUID = CBUUID(string: "7A1C3F0E-5B2D-4E8A-9C61-3D4F2B8E9A10")

    private var manager: CBPeripheralManager?
    /// 想不想广播：Mac 锁屏 / 睡眠时不广播，手机扫到了也不该来连
    private var wanted = true

    func start() {
        manager = CBPeripheralManager(delegate: self, queue: nil)
    }

    func set(advertising on: Bool) {
        wanted = on
        guard let m = manager, m.state == .poweredOn else { return }
        if on {
            if !m.isAdvertising { advertise(m) }
        } else {
            m.stopAdvertising()
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral.state == .poweredOn, wanted else { return }
        advertise(peripheral)
    }

    private func advertise(_ m: CBPeripheralManager) {
        m.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
            CBAdvertisementDataLocalNameKey: "ColorLink",
        ])
    }
}
