import ColorLinkCore
import SwiftUI
import UniformTypeIdentifiers

/// 状态栏面板：顶部连接状态与小按钮，下方照片区（最近三张，悬停：上半下载、下半复制）。
/// 拖文件时整个面板都是放置区，松手就发给手机。
/// 不常用的开关和操作收在右上角「⋯」菜单里。
struct PanelView: View {
    let close: () -> Void
    @EnvironmentObject var link: LinkController
    @EnvironmentObject var ui: PanelState

    private let panelRadius: CGFloat = 22
    private let dropInset: CGFloat = 6

    var body: some View {
        let dropping = ui.dropMode || ui.dropTargeted || link.transfer != nil
        VStack(alignment: .leading, spacing: 8) {
            header
            if link.isConnected {
                PhotoStrip()
            }
        }
        .padding(12)
        .frame(width: 256)
        .opacity(dropping ? 0.2 : 1)
        .overlay { if dropping { dropOverlay } }
        .animation(.easeOut(duration: 0.15), value: dropping)
        .animation(.easeOut(duration: 0.15), value: ui.dropTargeted)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL, .image], isTargeted: $ui.dropTargeted) { providers in
            // 松手的这一刻拖拽剪贴板里就是这次拖的东西，先同步读出文件
            let files = DragContent.files(NSPasteboard(name: .drag))
            Task {
                let urls = files.isEmpty ? await DragContent.imageFiles(from: providers) : files
                AppLog.write("拖入 \(providers.count) 项：\(files.isEmpty ? "图片数据 \(urls.count) 张" : "文件 \(files.count) 个")")
                await link.send(urls)
            }
            return true
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: panelRadius, style: .circular))
        // 玻璃的高光和阴影会画到形状外面，留一圈透明边距，不然会被窗口边缘裁掉
        .padding(FloatingPanel.margin)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 拖拽时盖满整个面板的提示；松手即发送
    private var dropOverlay: some View {
        let target = ui.dropTargeted
        let radius = panelRadius - dropInset
        return VStack(spacing: 4) {
            Image(systemName: link.transfer == nil ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                .font(.system(size: 24))
                .symbolEffect(.pulse, isActive: link.transfer != nil)
            Text(link.transfer ?? (target ? "松手发送到手机" : "拖到这里，发送到手机"))
                .font(.caption.weight(.semibold))
        }
        .foregroundStyle(target ? Color.accentColor : .primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: radius, style: .circular)
                .fill(target ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04))
        )
        .overlay(
            DropBorder(radius: radius)
                .foregroundStyle(target ? Color.accentColor : Color.secondary.opacity(0.5))
        )
        .padding(dropInset)
        .allowsHitTesting(false)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: link.isConnected ? "iphone.radiowaves.left.and.right" : "iphone.slash")
                .font(.body)
                .foregroundStyle(link.isConnected ? .green : .secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                if let subtitle {
                    // 平时一行（电量）；失败原因可能要两行
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            if !ui.dropMode {
                if link.isConnected {
                    dndButton
                    GlassButton(symbol: "photo.on.rectangle", help: "打开相册") {
                        close()
                        Windows.shared.showGallery()
                    }
                }
                // 弹出系统原生菜单。不用 SwiftUI 的 Menu：它会剥掉标签上的玻璃效果
                GlassButton(symbol: "ellipsis", help: "更多", action: showMoreMenu)
            }
        }
    }

    /// 手机免打扰：开着是实心月亮（带档位提示），关着是空心；手机没开通知使用权时变淡、不可点
    private var dndButton: some View {
        let mode = link.dnd
        let on = mode?.isOn == true
        return GlassButton(symbol: on ? "moon.fill" : "moon",
                           help: mode.map { $0.isOn ? "免打扰：\($0.title)" : "免打扰" } ?? "需要手机开通知使用权",
                           tint: on ? .accentColor : .primary) {
            Task { await link.toggleDnd() }
        }
        .disabled(mode == nil)
        .opacity(mode == nil ? 0.4 : 1)
    }

    private func showMoreMenu() {
        let menu = NSMenu()
        func toggle(_ title: String, _ on: Bool, enabled: Bool = true, _ set: @escaping (Bool) -> Void) {
            let item = ClosureMenuItem(title: title) { set(!on) }
            item.state = on ? .on : .off
            item.isEnabled = enabled
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        toggle("截图自动复制到剪贴板", link.autoCopyScreenshots) { link.autoCopyScreenshots = $0 }
        toggle("同步通知", link.mirrorNotifications) { link.mirrorNotifications = $0 }
        toggle("短信验证码自动复制", link.autoCopyCodes, enabled: link.mirrorNotifications) { link.autoCopyCodes = $0 }
        toggle("开机自启", LoginItem.enabled) { LoginItem.set($0) }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "配对手机…") { close(); Windows.shared.showPair() })
        if link.device != nil {
            menu.addItem(ClosureMenuItem(title: "取消配对") { link.forget() })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "导出诊断日志") { close(); Task { await link.exportDiagnostics() } })
        menu.addItem(ClosureMenuItem(title: "退出 ColorLink") { NSApp.terminate(nil) })
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private var title: String {
        switch link.state {
        case .searching, .retrying: "手机未连接"
        case .needsPairing: "待配对"
        case .connecting: "正在连接"
        case .connected(let name): shortPhoneName(name)
        case .paused: "已暂停"
        }
    }

    /// 平时是电量；正在接收文件、刚才的操作失败了、连不上要处理时，先说这些
    private var subtitle: String? {
        if let percent = link.receivingPercent { return "正在接收文件 \(percent)%" }
        if let notice = link.notice { return notice }
        if let problem = link.problem { return problem.rawValue }
        if case .needsPairing(let name) = link.state { return "发现 \(shortPhoneName(name))，在「⋯」里配对" }
        guard link.isConnected, let info = link.info, let battery = info.battery else { return nil }
        return "\(battery)%\(info.charging == true ? " · 充电中" : "")"
    }
}

/// 照片区：最近三张照片
struct PhotoStrip: View {
    @EnvironmentObject var link: LinkController

    var body: some View {
        HStack(spacing: 6) {
            ForEach(link.recent) { RecentThumb(item: $0) }
            // 还没取到、或手机上不满三张时用空格子占位
            ForEach(link.recent.count..<3, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 8).fill(.gray.opacity(0.13)).frame(width: 70, height: 70)
            }
        }
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 13).fill(Color.primary.opacity(0.04)))
    }
}

/// 一张最近照片：悬停时上半是“下载”（存到「文稿/Colorlink」），下半是“复制”（原图放进剪贴板）
struct RecentThumb: View {
    let item: MediaItem
    @EnvironmentObject var link: LinkController
    @State private var hovering = false
    @State private var state: ActionState = .idle

    enum ActionState: Equatable { case idle, working, done(String), failed }

    var body: some View {
        MediaThumb(item: item, markSize: 12)
            .frame(width: 70, height: 70)
            .overlay {
                switch state {
                case .idle where hovering:
                    VStack(spacing: 0) {
                        half("下载", "arrow.down.circle") { await link.save([item]) ? "已存" : nil }
                        Rectangle().fill(.white.opacity(0.25)).frame(height: 0.5)
                        half("复制", "doc.on.doc") { await link.copyToClipboard([item]) ? "已复制" : nil }
                    }
                case .idle: EmptyView()
                case .working: badge(nil, nil)
                case .done(let text): badge(text, "checkmark.circle.fill")
                case .failed: badge("失败", "xmark.circle.fill")
                }
            }
            // 外框 22、内边距 12 + 5，缩略图圆角取 8，和外框保持同心
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .onHover { hovering = $0 }
            .help(item.name)
    }

    /// 半边按钮：悬停的那半边颜色更深，提示点下去是哪个
    private func half(_ text: String, _ icon: String, action: @escaping () async -> String?) -> some View {
        HalfButton(text: text, icon: icon) {
            Task {
                state = .working
                state = await action().map { .done($0) } ?? .failed
                try? await Task.sleep(for: .seconds(1.2))
                state = .idle
            }
        }
    }

    private func badge(_ text: String?, _ icon: String?) -> some View {
        VStack(spacing: 2) {
            if let icon { Image(systemName: icon).font(.callout) } else { ProgressView().controlSize(.small) }
            if let text { Text(text).font(.caption2.weight(.semibold)) }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.4))
    }
}

private struct HalfButton: View {
    let text: String
    let icon: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon).font(.caption)
                Text(text).font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black.opacity(hovering ? 0.55 : 0.35))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// 面板右上角的小圆玻璃按钮（免打扰、相册、更多）。整个圆都能点，不只是中间的符号
private struct GlassButton: View {
    let symbol: String
    let help: String
    var tint: Color = .primary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// 用闭包响应的菜单项
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { handler() }
}
