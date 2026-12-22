import Foundation

/// 拖进悬浮窗的纯文字：先写成一份临时 txt，再走现有的文件通道发送。
///
/// 命名和移动端「剪贴板捕获」保持一致（剪贴板-yyyyMMdd-HHmmss.txt），
/// 接收端收到的就是一个普通的 txt，不需要改协议或接收逻辑。
/// 临时文件放在 Application Support 的 Clipboard 目录里，不进用户的下载目录。
enum TextTransfer {

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    /// 文字临时文件目录（和用户真正要发的文件分开，发送完可以安全清掉）
    static var directory: URL {
        let url = Config.supportDir.appendingPathComponent("Clipboard", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 把一段文字写成 txt，返回文件 URL；空白文字或写入失败返回 nil
    static func write(_ text: String) -> URL? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let stamp = stampFormatter.string(from: Date())
        let dir = directory
        var url = dir.appendingPathComponent("剪贴板-\(stamp).txt")
        var suffix = 2
        // 同一秒拖入两段文字：加序号，别互相覆盖
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("剪贴板-\(stamp)-\(suffix).txt")
            suffix += 1
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            Logger.write("写入文字临时文件失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// 是否为本模块生成的文字临时文件（只有这些才可以在发送后删除）
    static func isTemporary(_ url: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/")
    }

    /// 发送结束 / 取消选择后清掉对应的临时文件（普通文件不受影响）
    static func discard(_ urls: [URL]) {
        for url in urls where isTemporary(url) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 启动时清掉上次没发出去的残留
    static func cleanup() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory,
                                                     includingPropertiesForKeys: nil) else { return }
        for item in items {
            try? fm.removeItem(at: item)
        }
    }
}