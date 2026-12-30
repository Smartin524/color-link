import AppKit
import Foundation
import ColorLinkCore
import UniformTypeIdentifiers

/// 连接状态机：找手机 → 连接 → 订阅事件 → 断了就退避重连。整个过程无需人工干预。
@MainActor
final class LinkController: ObservableObject {
    enum State: Equatable {
        case searching
        case needsPairing(String)
        case connecting(String)
        case connected(String)
        case retrying(String)
        /// Mac 锁屏或睡眠中，主动断开，解锁后再连
        case paused
    }

    /// 连不上、而且要用户动手处理的原因。一直显示在面板上，连上就清掉
    enum Problem: String {
        case unpaired = "手机已取消配对，请重新配对"
        case certChanged = "手机证书变了，请重新配对"
        /// 手机在线、但 ColorLink 的端口拒绝连接超过 5 分钟
        case phoneAppDown = "手机上的 ColorLink 没在运行"
    }

    @Published private(set) var state: State = .searching {
        didSet { if state != oldValue { AppLog.write("状态：\(self.state)") } }
    }
    @Published private(set) var discovered: [DiscoveredPhone] = []
    @Published private(set) var problem: Problem?
    private var refusedSince: Date?
    /// 刚才那个操作的结果（多半是失败原因），显示在面板和相册的标题下面，几秒后自己消失
    @Published private(set) var notice: String?
    private var noticeTimer: Task<Void, Never>?

    @Published private(set) var client: PhoneClient?
    /// 当前这台手机（没连上时是上次连的那台），thumbs 和 library 都是它的，三个一起换
    @Published private(set) var device: PairedPhone?
    @Published private(set) var thumbs: ThumbnailCache?
    /// 手机相册在本机的完整副本
    @Published private(set) var library: MediaLibrary?
    @Published private(set) var info: DeviceInfo?
    /// 手机的免打扰档位；nil：没连上，或手机没开通知使用权（按钮不可用）
    var dnd: DndMode? { info?.dnd.flatMap(DndMode.init(rawValue:)) }
    /// 界面上显示的手机名（去掉品牌和版本后缀）
    var phoneName: String? { (info?.name ?? device?.name).map(shortPhoneName) }
    /// 连上后核对列表的任务；核对完才决定要不要补缩略图
    private var syncTask: Task<Void, Never>?
    /// 后台补缩略图的任务；只在手机充电时存在
    private var prefetchTask: Task<Void, Never>?
    /// 每次连上换一个新值，界面据此刷新列表
    @Published private(set) var connectionID = UUID()
    /// 手机上最新的三张照片，显示在状态栏面板里
    @Published private(set) var recent: [MediaItem] = []
    /// 发送文件到手机的进度提示；nil 表示空闲
    @Published private(set) var transfer: String?

    private(set) var sendingPercent: Int?
    private var currentSend: UUID?

    /// 每个分享事件独立计数，菜单栏按总字节显示并发接收进度。
    @Published private(set) var incoming: [UUID: Progress] = [:]

    var receivingPercent: Int? {
        guard !incoming.isEmpty else { return nil }
        let total = incoming.values.reduce(0.0) { $0 + Double($1.totalUnitCount) }
        let done = incoming.values.reduce(0.0) { $0 + Double($1.completedUnitCount) }
        return min(99, Int(100 * done / max(1, total)))
    }
    /// 已经下载到这台 Mac 的照片：「手机 ID/cacheKey」→ 本地路径。下载过的不再重新下，界面上打对勾
    @Published private(set) var downloads: [String: String] = UserDefaults.standard.dictionary(forKey: "downloads") as? [String: String] ?? [:]

    @Published var autoCopyScreenshots: Bool {
        didSet { UserDefaults.standard.set(autoCopyScreenshots, forKey: "autoCopyScreenshots") }
    }
    /// 同步手机通知，本机微信运行时跳过微信提醒
    @Published var mirrorNotifications: Bool {
        didSet { UserDefaults.standard.set(mirrorNotifications, forKey: "mirrorNotifications") }
    }
    /// 短信里识别到验证码就直接复制到剪贴板
    @Published var autoCopyCodes: Bool {
        didSet { UserDefaults.standard.set(autoCopyCodes, forKey: "autoCopyCodes") }
    }

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    private let originals = OriginalCache()
    private let browser = PhoneBrowser()
    private let beacon = BLEBeacon()
    private let knocks = KnockListener()
    /// 手机敲门时报来的最新地址，优先于 mDNS 和上次的地址
    private var knocked: [String: PhoneEndpoint] = [:]
    private var loop: Task<Void, Never>?
    /// 当前事件流；收到敲门判定为假连接时取消它
    private var streamTask: Task<Void, Error>?
    /// pause() 正在等的那一段；wake() 取消它就提前醒
    private var sleeper: Task<Void, Never>?
    /// Mac 锁屏 / 睡眠时不连手机：没人用，手机却要一直挂着连接和前台服务。两个标志任一为真就暂停
    private var asleep = false
    private var locked = false
    private var paused = false

    nonisolated static let demo = CommandLine.arguments.contains("--demo")

    init() {
        UserDefaults.standard.register(defaults: ["autoCopyScreenshots": true, "mirrorNotifications": true, "autoCopyCodes": true])
        autoCopyScreenshots = UserDefaults.standard.bool(forKey: "autoCopyScreenshots")
        mirrorNotifications = UserDefaults.standard.bool(forKey: "mirrorNotifications")
        autoCopyCodes = UserDefaults.standard.bool(forKey: "autoCopyCodes")
        // 没连上手机也能翻本机保存的相册
        if let p = PairedStore.all().first { use(p) }

        browser.onChange = { [weak self] phones in
            Task { @MainActor in
                guard let self, phones != self.discovered else { return }
                self.discovered = phones
                self.wake()
            }
        }
        // 录演示视频用（--demo）：只连指定的模拟手机，不搜索、不广播蓝牙、不发通知，免得弹出系统权限框
        if !Self.demo { browser.start() }

        knocks.tokenFor = { id in PairedStore.all().first { $0.deviceId == id }?.token }
        knocks.onKnock = { [weak self] knock in
            Task { @MainActor in
                guard let self else { return }
                AppLog.write("收到手机敲门：\(knock.endpoint)")
                self.knocked[knock.deviceId] = knock.endpoint
                if self.isConnected {
                    // 手机只在没有 Mac 连着（或刚换了网络）时才敲门。我们却显示“已连接”，
                    // 说明这条连接已经断了，只是没收到关闭通知（例如手机突然断 Wi-Fi）。立即断开重连，
                    // 不必等 events() 自己发现（要安静 3 分钟）
                    AppLog.write("已连接却收到敲门，判定为假连接，立即重连")
                    self.streamTask?.cancel()
                }
                self.wake()
            }
        }
        knocks.start()
        if Bundle.main.bundleIdentifier != nil, !Self.demo {
            // 以 .app 运行时才有 Info.plist 里的蓝牙用途说明，否则系统会直接终止进程
            beacon.start()
        }
        if !Self.demo { Notifier.setUp() }

        // 睡眠前主动断开（否则手机要等 TCP 重传放弃、十几分钟后才知道 Mac 走了）；醒来后看锁屏状态决定要不要连
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setAsleep(true) }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setAsleep(false) }
        }
        // 锁屏 / 解锁没有公开 API，这两条分布式通知是系统一直在发的
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setLocked(true) }
        }
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setLocked(false) }
        }

        loop = Task { await run() }
    }

    /// 发现变化、配对完成、Mac 唤醒时调用，打断正在进行的等待。
    func wake() {
        sleeper?.cancel()
    }

    /// 给用户看一句话。hold：一直留着，直到下一句（用在「正在…」上）
    func say(_ text: String, hold: Bool = false) {
        notice = text
        noticeTimer?.cancel()
        noticeTimer = hold ? nil : Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
    }

    // MARK: - 锁屏 / 睡眠

    private func setAsleep(_ v: Bool) {
        asleep = v
        updatePaused()
    }

    private func setLocked(_ v: Bool) {
        locked = v
        updatePaused()
    }

    /// 暂停：断开事件流（手机那边立刻收到关闭，前台服务退掉、蓝牙扫描恢复），停掉蓝牙广播免得手机白白敲门。
    /// 恢复：醒来时锁屏通知可能晚一拍才到，等 1 秒再连，免得连上又断
    private func updatePaused() {
        let p = asleep || locked
        guard p != paused else { return }
        paused = p
        AppLog.write(p ? "Mac \(asleep ? "睡眠" : "锁屏")，断开手机" : "Mac 已解锁，恢复连接")
        beacon.set(advertising: !p)
        if p {
            streamTask?.cancel()
            wake()
        } else {
            Task {
                try? await Task.sleep(for: .seconds(1))
                if !paused { wake() }
            }
        }
    }

    // MARK: - 配对

    func pair(phone: DiscoveredPhone?, manualAddress: String, code: String) async throws {
        let endpoint: PhoneEndpoint
        if let phone {
            endpoint = try await PhoneBrowser.resolve(phone.endpoint)
        } else {
            endpoint = try PhoneEndpoint(parsing: manualAddress)
        }
        let clientName = Host.current().localizedName ?? "Mac"
        let (r, cert) = try await PhoneClient.pair(endpoint: endpoint, code: code, clientName: clientName)
        PairedStore.save(PairedPhone(deviceId: r.deviceId, name: r.name, token: r.token, lastEndpoint: endpoint, certSHA256: cert))
        problem = nil
        wake()
    }

    func forget() {
        guard let id = device?.deviceId else { return }
        PairedStore.remove(id)
        knocked[id] = nil
        streamTask?.cancel()
        client?.disconnect()
        clearSession()
        clearDevice()
        problem = nil
        state = .searching
        wake()
    }

    /// 换成这台手机：相册和缩略图跟着换；还是同一台就只更新名字、地址
    private func use(_ p: PairedPhone) {
        if device?.deviceId != p.deviceId {
            thumbs = ThumbnailCache(deviceId: p.deviceId)
            library = MediaLibrary(deviceId: p.deviceId)
        }
        device = p
    }

    private func clearDevice() {
        device = nil
        library = nil
        thumbs = nil
        connectionID = UUID()
    }

    private func clearSession() {
        syncTask?.cancel()
        syncTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        client = nil
        recent = []
        info = nil
    }

    // MARK: - 主循环

    /// 找不到手机时看看它本身在不在：手机在线、但 ColorLink 的端口直接拒绝连接，说明手机上的 ColorLink 没在运行
    /// （被系统停了，而且自己没恢复）。被杀后通常几分钟内会自己回来，所以持续 5 分钟以上才提示，每次只发一条通知
    private func checkPhoneApp() async {
        guard let ep = PairedStore.all().first?.lastEndpoint else { return }
        guard await PortProbe.check(host: ep.host, port: ep.port) == .refused else {
            refusedSince = nil
            if problem == .phoneAppDown { problem = nil }
            return
        }
        let since = refusedSince ?? Date()
        refusedSince = since
        guard problem != .phoneAppDown, Date().timeIntervalSince(since) >= 5 * 60 else { return }
        problem = .phoneAppDown
        AppLog.write("手机在线，但 ColorLink 没在运行（\(ep) 拒绝连接已超过 5 分钟）")
        Notifier.post(title: Problem.phoneAppDown.rawValue, body: "可能被系统停掉了，在手机上打开一下 ColorLink 就能恢复")
    }

    private func run() async {
        var backoff = 1.0
        while !Task.isCancelled {
            if paused {
                state = .paused
                await pause(3600) // 解锁 / 醒来时 wake() 会提前结束
                backoff = 1
                continue
            }
            guard let (paired, endpoint) = await target() else {
                let pairedIDs = Set(PairedStore.all().map(\.deviceId))
                if let unpaired = discovered.first(where: { !pairedIDs.contains($0.deviceId ?? "") }) {
                    state = .needsPairing(unpaired.name)
                } else {
                    state = .searching
                }
                if discovered.isEmpty, !Self.demo { browser.start() }
                if pairedIDs.isEmpty {
                    await pause(30)
                } else {
                    await checkPhoneApp()
                    // 配过对但暂时找不到：按退避间隔继续探测上次的地址和网关
                    await pause(backoff)
                    backoff = min(backoff * 2, 15)
                }
                continue
            }

            state = .connecting(paired.name)
            let c = PhoneClient(endpoint: endpoint, token: paired.token, certSHA256: paired.certSHA256)
            do {
                let info = try await c.info(timeout: 4)
                // 连接途中锁屏 / 睡眠：那时还没有事件流可断，这里不接着连，回到循环开头进入暂停
                // 配对可能在等待网络时被取消或替换，不能再写回旧凭据。
                guard !paused, PairedStore.all().contains(paired) else { continue }
                var p = paired
                p.lastEndpoint = endpoint
                p.name = info.name
                if p.certSHA256 == nil, let cert = c.pin.seen {
                    // 升级前配的对：第一次用 HTTPS 连上时记下手机的证书，以后只认它
                    p.certSHA256 = cert
                    AppLog.write("记下手机证书指纹 \(cert.prefix(16))…")
                }
                PairedStore.save(p)

                use(p)
                self.client = c
                self.info = info
                connectionID = UUID()
                refusedSince = nil
                problem = nil
                state = .connected(p.name)
                backoff = 1
                Task { await refreshRecent() }
                if let library { startBackgroundSync(c, library: library) }

                let stream = Task {
                    for try await event in c.events(wechat: true) {
                        guard !Task.isCancelled, self.client === c else { break }
                        self.handle(event, client: c)
                    }
                }
                streamTask = stream
                defer { streamTask = nil }
                try await stream.value
            } catch PhoneError.unauthorized {
                // 手机上点了「取消所有电脑的配对」
                AppLog.write("手机返回 401，已取消配对")
                if PairedStore.all().contains(where: { $0.deviceId == paired.deviceId && $0.token == paired.token }) {
                    PairedStore.remove(paired.deviceId)
                    if device?.deviceId == paired.deviceId { clearDevice() }
                    problem = .unpaired
                }
            } catch where c.pin.mismatch {
                // 手机重装过 ColorLink（证书跟着换了），或者有别的设备冒充这台手机。令牌没有发出去
                AppLog.write("\(endpoint) 的证书和配对时不一样，没有连接")
                problem = .certChanged
            } catch {
                // 锁屏 / 睡眠时是自己取消的，不算失败
                if !paused { AppLog.write("连接 \(endpoint) 失败：\(error)") }
            }

            clearSession()
            if !PairedStore.all().contains(where: { $0.deviceId == paired.deviceId }) { continue }
            state = .retrying(paired.name)
            if !knocked.isEmpty { continue } // 手机刚敲过门，不用等
            await pause(backoff)
            backoff = min(backoff * 2, 15)
        }
    }

    /// 选一个要连的手机：手机敲门报来的地址 > mDNS 刚发现的地址 > 上次成功的地址 / 网关。
    private func target() async -> (PairedPhone, PhoneEndpoint)? {
        let paired = PairedStore.all()
        for p in paired {
            // 敲门包带签名，已经验证过身份
            if let ep = knocked.removeValue(forKey: p.deviceId) { return (p, ep) }
        }
        for p in paired {
            if let d = discovered.first(where: { $0.deviceId == p.deviceId }),
               let ep = try? await PhoneBrowser.resolve(d.endpoint) {
                return (p, ep)
            }
        }
        // 没有敲门也没有 mDNS：试上次的地址，以及网关（Mac 连着手机热点时，网关就是手机）。
        // 先不带令牌核对设备 ID，对上了才连
        let gateway = PhoneBrowser.defaultGateway()
        for p in paired {
            var candidates: [PhoneEndpoint] = []
            if let ep = p.lastEndpoint { candidates.append(ep) }
            if let gw = gateway {
                let ep = PhoneEndpoint(host: gw, port: p.lastEndpoint?.port ?? 8765)
                if !candidates.contains(ep) { candidates.append(ep) }
            }
            for ep in candidates where await PhoneClient.identify(ep, certSHA256: p.certSHA256) == p.deviceId {
                return (p, ep)
            }
        }
        return nil
    }

    /// 等待指定秒数，期间若有 wake() 则提前返回。
    private func pause(_ seconds: Double) async {
        let sleep = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
        sleeper = sleep
        await sleep.value
    }

    // MARK: - 事件

    private func handle(_ event: PhoneEvent, client c: PhoneClient) {
        switch event {
        case .hello(let info):
            self.info = info
            updatePrefetch()

        case .dnd(let mode):
            AppLog.write("手机免打扰：\(mode.title)")
            info?.dnd = mode.rawValue

        case .power(let charging, let battery):
            AppLog.write(charging ? "手机已接上电源" : "手机已拔掉电源")
            info?.charging = charging
            if let battery { info?.battery = battery }
            updatePrefetch()

        case .media:
            Task { await refreshRecent() }

        case .screenshot(let item):
            AppLog.write("收到截图事件 \(item.name)")
            Task { await refreshRecent() }
            guard autoCopyScreenshots else { return }
            Task {
                do {
                    let data = try await c.screenshotData(item)
                    guard client === c, autoCopyScreenshots else { return }
                    if Clipboard.copyImage(NSImage(data: data)) {
                        Notifier.post(title: "截图已复制", body: "")
                    } else {
                        AppLog.write("截图复制失败")
                    }
                } catch {
                    AppLog.write("截图下载失败：\(error)")
                }
            }

        case .notification(let n):
            guard mirrorNotifications, n.shouldMirror(wechatRunning: Self.wechatRunning) else { return }
            // 只在短信里找验证码：别的 App 的通知里的数字（订单号、金额）不能当验证码复制走。
            // 旧版手机不带 sms 字段，那时只转发短信，按短信处理
            let isSms = n.sms ?? true
            let code = isSms ? VerificationCode.extract(from: n.text) : nil
            // 日志里不记通知内容和验证码
            AppLog.write("收到\(isSms ? "短信" : "通知（\(n.app)）")（\(n.text.count) 字）\(isSms ? "，\(code == nil ? "没有识别出验证码" : "识别出验证码\(autoCopyCodes ? "并已复制" : "")")" : "")")
            if let code {
                if autoCopyCodes { Clipboard.copyText(code) }
                Notifier.post(
                    title: "验证码 \(code)\(autoCopyCodes ? "（已复制）" : "")",
                    body: "\(n.title)：\(n.text)",
                    id: n.key
                )
            } else {
                // 标题：App 名 · 通知标题；短信 App 的名字就是「信息」，和原来的「短信 · 发件人」一个意思
                Notifier.post(title: "\(n.app) · \(n.title)", body: n.text, id: n.key)
            }

        case .shared(let files, let receipt):
            AppLog.write("开始接收手机分享：\(files.count) 个文件，\(files.reduce(Int64(0)) { $0 + $1.size }) 字节")
            Task { await receiveShared(files, receipt: receipt, client: c) }

        case .clipboard(let text, let receipt):
            let copied = Clipboard.copyText(text)
            confirm(receipt, success: copied, client: c)
            if copied { Notifier.post(title: "已收到手机发来的文字", body: text) } else { AppLog.write("手机文字复制失败") }

        case .unknown:
            break
        }
    }

    private static var wechatRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.xinWeChat")
            .contains { !$0.isTerminated }
    }

    private func confirm(_ receipt: String?, success: Bool, client c: PhoneClient) {
        Task {
            do { try await c.confirm(receipt, success: success) } catch { AppLog.write("分享回执发送失败：\(error)") }
        }
    }

    /// 手机分享的所有文件直接存进「文稿/Colorlink」，并放进剪贴板
    private func receiveShared(_ files: [SharedFile], receipt: String?, client c: PhoneClient) async {
        let batch = UUID()
        let total = files.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let progress = Progress(totalUnitCount: total)
        incoming[batch] = progress
        defer { incoming[batch] = nil }
        var saved: [URL] = []
        for f in files {
            let offset = progress.completedUnitCount
            do {
                let url = try await c.download(f, to: AppDirs.downloads) { [weak self] bytes in
                    guard let self, !Task.isCancelled, let active = self.incoming[batch] else { return }
                    active.completedUnitCount = max(active.completedUnitCount, offset + bytes)
                    self.incoming[batch] = active
                }
                progress.completedUnitCount = offset + f.size
                saved.append(url)
            } catch {
                AppLog.write("取分享的文件失败：\(error.localizedDescription)")
            }
        }
        let success = !files.isEmpty && saved.count == files.count
        AppLog.write("手机分享已保存 \(saved.count)/\(files.count) 个文件，发送回执：\(success)")
        confirm(receipt, success: success, client: c)
        guard client === c else { return }
        guard !saved.isEmpty else {
            Notifier.post(title: "接收文件失败", body: "未能保存手机分享的文件，请检查连接和可用空间。")
            return
        }
        let images = saved.filter { (UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image)) == true }
        // 一张图片放图片数据，哪里都能粘贴；其他情况放文件
        let copied = saved.count == 1 && images.count == 1 ? Clipboard.copyImage(at: saved[0]) : Clipboard.copyFiles(saved)
        let what = saved.count == 1 ? (images.count == 1 ? "图片" : saved[0].lastPathComponent)
            : images.count == saved.count ? "\(saved.count) 张图片" : "\(saved.count) 个文件"
        Notifier.post(
            title: "收到手机分享的\(what)",
            body: (copied ? "已复制，可以直接 ⌘V 粘贴；" : "") + "点按在 Finder 中显示",
            image: images.first,
            reveal: saved
        )
    }

    // MARK: - 最近照片 / 发送到手机

    func refreshRecent() async {
        guard let c = client else { return }
        // 多要几张，按和相册一样的日期（拍摄 → 修改 → 加入）重排：
        // 旧版手机只按「拍摄，没有就加入」排，刚从微信存的旧图会占满前三张
        if let page = try? await c.media(kind: .image, offset: 0, limit: 12, recent: true), client === c {
            recent = Array(page.items.newestFirst().prefix(3))
        }
    }

    /// 打开面板时问一次电量。平时不问：电量和充电状态靠手机推的事件更新，定时问会把深睡的手机叫醒
    func refreshInfo() async {
        guard let c = client, let info = try? await c.info(timeout: 5), client === c else { return }
        self.info = info
        updatePrefetch()
    }

    // MARK: - 免打扰

    /// 面板上的免打扰按钮：关着就开成「仅优先」，开着（不管哪一档）就关。手机等系统改完才回，回的是实际档位
    func toggleDnd() async {
        guard let c = client, let current = dnd else { return }
        let target: DndMode = current.isOn ? .all : .priority
        do {
            let actual = try await c.setDnd(target)
            guard client === c else { return }
            self.info?.dnd = actual.rawValue
            if actual.isOn != target.isOn {
                // 手机上手动开的勿扰，Mac 只能关自己开的那个
                say(target.isOn ? "手机没有开启免打扰" : "免打扰是在手机上开的，Mac 关不掉")
                AppLog.write("免打扰没改成：想要 \(target.title)，手机是 \(actual.title)")
            }
        } catch {
            say("免打扰设置失败：\(error.localizedDescription)")
            AppLog.write("免打扰设置失败：\(error)")
        }
    }

    // MARK: - 本机相册副本

    /// 连上后在后台把照片、视频列表和手机核对一遍，核对完再看要不要补缩略图
    private func startBackgroundSync(_ c: PhoneClient, library: MediaLibrary) {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            for kind in [MediaKind.image, .video] { await library.sync(kind, client: c) }
            guard let self, !Task.isCancelled else { return }
            self.syncTask = nil
            self.updatePrefetch()
        }
    }

    /// 本机还没有的缩略图只在手机充电时补：生成缩略图要占手机 CPU，不充电时相册里看到哪张再取哪张。
    /// 开始和停下都由手机推来的充电事件（和 hello）决定，不定时去问手机：每问一次都会把深睡的手机叫醒。
    /// 连上时、充电状态变了时、列表核对完时各调一次，随时可以调
    private func updatePrefetch() {
        guard let c = client, let library, let thumbs, info?.charging == true, syncTask == nil else {
            prefetchTask?.cancel()
            prefetchTask = nil
            return
        }
        guard prefetchTask == nil else { return }
        prefetchTask = Task { [weak self] in
            // 被取消的任务不是当前任务（取消时已经换掉了），别把新任务的记录抹掉
            defer { if !Task.isCancelled { self?.prefetchTask = nil } }
            var announced = false
            // 取不到的（手机上生成不了缩略图的文件）本次连接里不再重试，否则会一直重复请求
            var failed = Set<String>()
            while !Task.isCancelled {
                let missing = [MediaKind.image, .video].flatMap { library.lists[$0]?.items ?? [] }
                    .filter { !failed.contains($0.cacheKey) && !thumbs.has($0) }
                guard !missing.isEmpty else {
                    if announced {
                        AppLog.write("缩略图已全部存到本机" + (failed.isEmpty ? "" : "（\(failed.count) 张手机上生成不了，跳过）"))
                    }
                    return
                }
                if !announced {
                    AppLog.write("手机在充电，后台补齐缩略图：还差 \(missing.count) 张")
                    announced = true
                }
                // 每轮最多 200 张、同时 3 个请求；拔掉电源时任务被取消，一轮做完就停
                var queue = missing.prefix(200).makeIterator()
                let failedNow = await withTaskGroup(of: String?.self) { group in
                    func add(_ item: MediaItem) {
                        group.addTask { await thumbs.prefetch(item, client: c) ? nil : item.cacheKey }
                    }
                    for _ in 0..<3 { if let item = queue.next() { add(item) } }
                    var failed: [String] = []
                    while let result = await group.next() {
                        if let key = result { failed.append(key) }
                        if Task.isCancelled { break }
                        if let item = queue.next() { add(item) }
                    }
                    return failed
                }
                failed.formUnion(failedNow)
            }
        }
    }

    // MARK: - 已下载

    func mediaKey(_ item: MediaItem) -> String { "\(device?.deviceId ?? "")/\(item.cacheKey)" }

    /// 这张照片下载到本机的文件；文件被删了就当没下载过
    func localCopy(_ item: MediaItem) -> URL? {
        guard let path = downloads[mediaKey(item)] else { return nil }
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    func isDownloaded(_ item: MediaItem) -> Bool { localCopy(item) != nil }

    /// 下载到 dir；已经下载过（不管在哪个文件夹）就直接返回那份，不重新下载
    func download(_ item: MediaItem, to dir: URL) async throws -> URL {
        if let local = localCopy(item) { return local }
        guard let c = client else { throw PhoneError.notConnected }
        let key = mediaKey(item)
        let url = try await c.download(item, to: dir)
        downloads[key] = url.path
        UserDefaults.standard.set(downloads, forKey: "downloads")
        return url
    }

    // MARK: - 删除

    /// 把手机上的照片 / 视频移到「最近删除」。返回 true：已经移走；false：失败，或还等着在手机上确认
    func trash(_ items: [MediaItem]) async -> Bool {
        do {
            guard let c = client else { throw PhoneError.notConnected }
            let r = try await c.trash(items)
            AppLog.write("删除手机上的 \(items.count) 项：已移走 \(r.trashed)，等待手机确认 \(r.pending)")
            say(r.pending ? "请在手机上确认删除" : "已移到手机的「最近删除」")
            if !r.pending {
                for (kind, gone) in Dictionary(grouping: items, by: \.kind) {
                    library?.remove(Set(gone.map(\.id)), kind: kind)
                }
            }
            await refreshRecent()
            return !r.pending
        } catch {
            say("删除失败：\(error.localizedDescription)")
            return false
        }
    }

    func cachedOriginal(_ item: MediaItem) -> URL? {
        if let local = localCopy(item) { return local }
        guard let id = device?.deviceId else { return nil }
        return OriginalCache.stored(item, deviceID: id)
    }

    func original(_ item: MediaItem) async throws -> URL {
        if let local = cachedOriginal(item) { return local }
        guard let c = client, let id = device?.deviceId else { throw PhoneError.notConnected }
        return try await originals.fetch(item, deviceID: id, client: c)
    }

    /// 下载原图存到「文稿/Colorlink」；下载过的不重新下。全部存好才返回 true
    func save(_ items: [MediaItem]) async -> Bool {
        var failure: Error?
        for (i, item) in items.enumerated() {
            if items.count > 1 { say("正在下载 \(i + 1)/\(items.count)…", hold: true) }
            do { _ = try await download(item, to: AppDirs.downloads) } catch { failure = error }
        }
        if let failure { say("下载失败：\(failure.localizedDescription)") }
        return failure == nil
    }

    /// 一张图片：放图片数据，哪里都能粘贴；多项：放文件，粘贴到 Finder、微信等会是多个文件
    func copyToClipboard(_ items: [MediaItem]) async -> Bool {
        do {
            var urls: [URL] = []
            let source = device?.deviceId
            for item in items {
                urls.append(try await original(item))
                guard device?.deviceId == source else { throw PhoneError.notConnected }
            }
            let ok = urls.count == 1 && items[0].kind == .image ? Clipboard.copyImage(at: urls[0]) : Clipboard.copyFiles(urls)
            if !ok { say("复制失败") }
            return ok
        } catch {
            say("复制失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 把拖进来的文件发给手机。文件夹会被跳过。
    func send(_ urls: [URL]) async {
        let files = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
        guard !files.isEmpty else { return }
        let sendID = UUID()
        currentSend = sendID
        sendingPercent = nil
        guard let c = client else {
            transfer = "手机未连接"
            try? await Task.sleep(for: .seconds(1.5))
            if currentSend == sendID { transfer = nil }
            return
        }
        var done = 0
        for (i, url) in files.enumerated() {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let label = files.count == 1 ? "正在发送" : "正在发送 \(i + 1)/\(files.count)"
            if currentSend == sendID {
                sendingPercent = size > 0 ? 0 : nil
                transfer = size > 0 ? "\(label) 0%" : "\(label)…"
            }
            do {
                try await c.upload(file: url, batch: (sendID.uuidString, i, files.count)) { [weak self] bytes in
                    guard let self, !Task.isCancelled, currentSend == sendID, size > 0 else { return }
                    let percent = min(99, Int(100 * Double(bytes) / Double(size)))
                    sendingPercent = percent
                    transfer = "\(label) \(percent)%"
                }
                done += 1
            } catch {
                say("发送失败：\(error.localizedDescription)")
                AppLog.write("发送文件失败：\(error)")
            }
        }
        guard currentSend == sendID else { return }
        sendingPercent = nil
        transfer = done == files.count ? "已发送到手机 ✓" : "已发送 \(done)/\(files.count)"
        AppLog.write("发送文件到手机：成功 \(done)/\(files.count)")
        await refreshRecent()
        try? await Task.sleep(for: .seconds(1.5))
        if currentSend == sendID { transfer = nil }
    }
}
