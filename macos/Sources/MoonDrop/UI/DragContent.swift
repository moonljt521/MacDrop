import AppKit

/// 拖进悬浮窗的内容分类。
enum DragContent {
    /// 本机文件 / 文件夹
    case files([URL])
    /// 跨机拖放：拿不到本地 URL，只能拿到文件名
    case remoteNames([String])
    /// 选中的文字（或拖链接时拿到的 URL 文本）
    case text(String)
    /// 不是悬浮窗认识的内容
    case none
}

/// 按粘贴板类型判断拖进来的是什么。
///
/// 关键点：只要粘贴板里带 public.file-url 就按文件处理 —— Finder 拖文件时
/// 也会顺带放一份文件名文本，不能把那个文件名当成「文字」发出去；
/// 跨机拖放拿不到本地 URL 时，仍然退回读文件名，和原来的行为一致。
enum DragContentReader {

    static func read(from pasteboard: NSPasteboard) -> DragContent {
        let types = pasteboard.types ?? []

        if types.contains(.fileURL) {
            if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                                 options: [.urlReadingFileURLsOnly: true]) as? [URL],
               !urls.isEmpty {
                return .files(urls)
            }
            if let names = pasteboard.readObjects(forClasses: [NSString.self],
                                                  options: nil) as? [String],
               !names.isEmpty {
                return .remoteNames(names)
            }
            return .none
        }

        if let text = pasteboard.string(forType: .string),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(text)
        }
        // 从浏览器拖链接时可能只有 public.url，没有纯文本
        if let link = pasteboard.string(forType: .URL),
           !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(link)
        }
        return .none
    }

    /// 悬停提示用：这次拖进来的是不是文字
    static func isText(_ pasteboard: NSPasteboard) -> Bool {
        if case .text = read(from: pasteboard) { return true }
        return false
    }
}