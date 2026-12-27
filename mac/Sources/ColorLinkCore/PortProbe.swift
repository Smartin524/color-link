import Foundation
import Network

/// 看手机上 ColorLink 的端口：通了、被拒绝（手机在线但 ColorLink 没在运行），还是根本连不到（手机不在这个网络）。
public enum PortProbe {
    public enum Result: Sendable { case open, refused, unreachable }

    public static func check(host: String, port: Int, timeout: TimeInterval = 3) async -> Result {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return .unreachable }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
        return await withCheckedContinuation { cont in
            let once = Once()
            @Sendable func finish(_ r: Result) {
                once.run {
                    conn.cancel()
                    cont.resume(returning: r)
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.open)
                case .waiting(.posix(.ECONNREFUSED)), .failed(.posix(.ECONNREFUSED)):
                    finish(.refused)
                case .failed:
                    finish(.unreachable)
                default:
                    break
                }
            }
            conn.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(.unreachable) }
        }
    }
}
