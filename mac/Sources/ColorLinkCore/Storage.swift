import Foundation

public struct PairedPhone: Codable, Hashable, Sendable {
    public var deviceId: String
    public var name: String
    public var token: String
    public var lastEndpoint: PhoneEndpoint?
    /// 手机 HTTPS 证书的 SHA-256 指纹（见 CertPin）。升级前配的对没有，第一次连上时补记
    public var certSHA256: String?

    public init(deviceId: String, name: String, token: String, lastEndpoint: PhoneEndpoint?, certSHA256: String?) {
        self.deviceId = deviceId
        self.name = name
        self.token = token
        self.lastEndpoint = lastEndpoint
        self.certSHA256 = certSHA256
    }
}

/// 已配对的手机。雏形阶段存在 UserDefaults 里，正式版应改存钥匙串。
public enum PairedStore {
    private static let key = "pairedPhones"

    public static func all() -> [PairedPhone] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([PairedPhone].self, from: data)) ?? []
    }

    public static func save(_ phone: PairedPhone) {
        var list = all().filter { $0.deviceId != phone.deviceId }
        list.insert(phone, at: 0)
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: key)
    }

    public static func remove(_ deviceId: String) {
        let list = all().filter { $0.deviceId != deviceId }
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: key)
    }
}

public enum AppDirs {
    public static var caches: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ColorLink")
    }

    /// 这台手机在本机长期保存的数据（相册列表、缩略图）。放在「应用程序支持」而不是「缓存」：缓存可能被系统清掉
    public static func library(_ deviceId: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ColorLink/\(deviceId)")
    }

    /// 用户保存的照片、截图和接收文件直接放在「文稿/Colorlink」。
    public static var downloads: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Colorlink", isDirectory: true)
    }
}

/// 缩略图的磁盘缓存（解码好的图在内存里另有一份，见 App 里的 ThumbImages）。同一张图同时被请求多次时只发一次网络请求。
public actor ThumbnailCache {
    private let dir: URL
    private var inflight: [String: Task<Data?, Never>] = [:]

    public init(deviceId: String) {
        dir = AppDirs.library(deviceId).appendingPathComponent("thumbs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private nonisolated func file(_ item: MediaItem) -> URL { dir.appendingPathComponent(item.cacheKey + ".jpg") }

    /// 只读本机保存的（手机没连上时用）
    public nonisolated func stored(_ item: MediaItem) -> Data? {
        try? Data(contentsOf: file(item))
    }

    /// 本机存着的缩略图文件，快速预览直接用它，不用另存一份
    public nonisolated func storedURL(_ item: MediaItem) -> URL? { has(item) ? file(item) : nil }

    /// 本机是否已经存了这张缩略图
    public nonisolated func has(_ item: MediaItem) -> Bool {
        FileManager.default.fileExists(atPath: file(item).path)
    }

    /// 后台补齐用：只存到磁盘。返回是否成功
    public nonisolated func prefetch(_ item: MediaItem, client: PhoneClient) async -> Bool {
        if has(item) { return true }
        guard let d = try? await client.thumbnail(item) else { return false }
        return (try? d.write(to: file(item), options: .atomic)) != nil
    }

    public func data(for item: MediaItem, client: PhoneClient) async -> Data? {
        let key = item.cacheKey
        if let t = inflight[key] { return await t.value }

        let file = file(item)
        let task = Task.detached(priority: .userInitiated) { () -> Data? in
            if let d = try? Data(contentsOf: file) { return d }
            guard let d = try? await client.thumbnail(item) else { return nil }
            try? d.write(to: file, options: .atomic)
            return d
        }
        inflight[key] = task
        defer { inflight[key] = nil }
        return await task.value
    }

    public func clearDisk() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}
