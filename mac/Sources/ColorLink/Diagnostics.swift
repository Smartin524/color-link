import AppKit
import ColorLinkCore

extension LinkController {
    /// 诊断日志直接导出到「文稿/Colorlink」，同批文件使用相同前缀。
    func exportDiagnostics() async {
        let stamp = Date().formatted(.iso8601.year().month().day().dateSeparator(.omitted)
            .time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let dir = AppDirs.downloads
        let prefix = "诊断日志-\(stamp)-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var summary = [
            "导出时间：\(Date())",
            "macOS：\(ProcessInfo.processInfo.operatingSystemVersionString)",
            "状态：\(state)\(problem.map { "（\($0.rawValue)）" } ?? "")",
            "手机：\(device?.name ?? "未配对") \(client?.endpoint.description ?? "")",
            "手机信息：\(info.map { "\($0.model) / Android \($0.android) / 电量 \($0.battery ?? -1)%" } ?? "无")",
            "设置：截图自动复制=\(autoCopyScreenshots) 同步通知=\(mirrorNotifications) 验证码自动复制=\(autoCopyCodes)",
        ]
        if let c = client {
            do {
                try await c.logs().write(to: dir.appendingPathComponent("\(prefix)-手机.log"), atomically: true, encoding: .utf8)
                summary.append("手机日志：已导出")
            } catch {
                summary.append("手机日志：获取失败（\(error.localizedDescription)）")
            }
        } else {
            summary.append("手机日志：手机未连接，没有导出")
        }
        try? AppLog.dump().write(to: dir.appendingPathComponent("\(prefix)-Mac.log"), atomically: true, encoding: .utf8)
        try? summary.joined(separator: "\n").write(to: dir.appendingPathComponent("\(prefix)-概况.txt"), atomically: true, encoding: .utf8)
        AppLog.write("已导出诊断日志")
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }
}
