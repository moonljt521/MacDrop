import SwiftUI
import UIKit
import UserNotifications

@main
struct MoonDropApp: App {

    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .task { model.start() }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 通知的注册必须早于任何一次投递：从通知冷启动时，系统的回调会紧跟着启动流程到达
        NotificationBridge.shared.install()
        return true
    }
}

/// App 不在前台时用本机通知替代界面弹框。
///
/// 两件事：确认收到文件（通知上带「接收 / 拒绝」两个按钮，不用打开 App 就能处理），
/// 以及接收完成（点通知进 App 的传输记录）。
final class NotificationBridge: NSObject, UNUserNotificationCenterDelegate {

    static let shared = NotificationBridge()

    private enum Action {
        static let accept = "MACDROP_ACCEPT"
        static let reject = "MACDROP_REJECT"
    }

    private static let categoryID = "MACDROP_RECEIVE"
    private static let historyKey = "openHistory"

    /// (batchID, accepted)：用户在通知上点了接收 / 拒绝
    var onResolve: ((String, Bool) -> Void)?
    /// 点了「接收完成」的通知：把界面带到传输记录
    var onOpenHistory: (() -> Void)?

    private var isForeground: Bool {
        UIApplication.shared.applicationState == .active
    }

    func install() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let accept = UNNotificationAction(identifier: Action.accept, title: moonT("接收"), options: [])
        let reject = UNNotificationAction(identifier: Action.reject, title: moonT("拒绝"),
                                          options: [.destructive])
        let category = UNNotificationCategory(identifier: Self.categoryID,
                                              actions: [reject, accept],
                                              intentIdentifiers: [],
                                              options: [])
        center.setNotificationCategories([category])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func showConfirmation(batchID: String, senderName: String, fileCount: Int,
                          totalBytes: Int64, firstName: String) {
        guard !isForeground else { return }
        let content = UNMutableNotificationContent()
        content.title = moonTF("%@ 请求发送文件", senderName)
        let size = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        content.body = fileCount > 1
            ? moonTF("%d 个文件，共 %@ · 首个：%@", fileCount, size, firstName)
            : moonTF("%@ · %@", firstName, size)
        content.categoryIdentifier = Self.categoryID
        content.userInfo = ["batchID": batchID]
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier(for: batchID),
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func showReceived(name: String) {
        guard !isForeground else { return }
        let content = UNMutableNotificationContent()
        content.title = moonT("接收完成")
        content.body = moonTF("已接收：%@", name)
        content.userInfo = [Self.historyKey: true]
        content.sound = .default
        let request = UNNotificationRequest(identifier: "received-\(UUID().uuidString)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func dismissConfirmation(batchID: String) {
        let center = UNUserNotificationCenter.current()
        let id = identifier(for: batchID)
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }

    /// 回到前台后由界面弹框接手，通知就不该继续挂着
    func dismissAllConfirmations() {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notes in
            let ids = notes
                .map(\.request)
                .filter { $0.content.categoryIdentifier == Self.categoryID }
                .map(\.identifier)
            guard !ids.isEmpty else { return }
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    private func identifier(for batchID: String) -> String { "confirm-\(batchID)" }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // 前台有界面提示，系统横幅会重复
        completionHandler([])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        if let batchID = content.userInfo["batchID"] as? String {
            switch response.actionIdentifier {
            case Action.accept:
                onResolve?(batchID, true)
                dismissConfirmation(batchID: batchID)
            case Action.reject:
                onResolve?(batchID, false)
                dismissConfirmation(batchID: batchID)
            default:
                // 点通知本体：打开 App，界面里的弹框会接着处理
                break
            }
        } else if content.userInfo[Self.historyKey] as? Bool == true {
            onOpenHistory?()
        }
        completionHandler()
    }
}
