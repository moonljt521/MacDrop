import Foundation
import PhotosUI
import SwiftUI
import UIKit

@MainActor
final class AppModel: ObservableObject {

    private static let deviceIDKey = "com.macdrop.mobile.deviceID"
    private static let deviceNameKey = "com.macdrop.mobile.deviceName"
    private static let autoSaveKey = "com.macdrop.mobile.autoSavePhotos"
    private static let autoClipboardKey = "com.macdrop.mobile.autoCaptureClipboard"
    private static let clipboardHashKey = "com.macdrop.mobile.clipboardHash"
    private static let clipboardAtKey = "com.macdrop.mobile.clipboardAt"
    private static let savedPhotosKey = "com.macdrop.mobile.savedPhotoPaths"
    private static let sentKey = "com.macdrop.mobile.sentRecords"
    private static let appGroupID = "group.com.macdrop.mobile"
    /// 雷达动画的最短展示时长：快网络下扫描转瞬即逝，一闪而过等于没反馈
    private static let minimumScanDuration: TimeInterval = 1
    /// 扫描结论在副标题上停留的时间
    private static let summaryDuration: TimeInterval = 5
    /// 同一段剪贴板文本在这个时间窗内不重复捕获
    private static let clipboardRepeatWindow: TimeInterval = 600
    /// 系统「允许粘贴」提示要人来点，可能过几十秒才被处理，
    /// 所以这里按递增的间隔重试，累计约一分钟内都还有机会读到内容。
    private static let clipboardRetryDelays: [TimeInterval] = [1, 2, 3, 5, 8, 13, 21]

    @Published var deviceName: String
    let deviceID: String
    let store: FileStore
    let server: TransferServer
    let browser: PeerBrowser
    /// 当前 Wi-Fi 名称（需要用户授权才拿得到名字）
    let wifi = WiFiInfo()

    private let client = TransferClient()
    private let defaults = UserDefaults.standard

    @Published private(set) var peers: [Peer] = []
    @Published private(set) var listenPort: UInt16 = 0
    @Published var showingDevicePicker = false
    @Published private(set) var scanning = false
    /// 本次扫描已经命中的设备数
    @Published private(set) var scanFound: Int = 0
    /// 扫描结束后的结论，短暂显示在副标题上
    @Published private(set) var scanSummary: String = ""
    /// 收到的图片/视频自动写进系统相册
    @Published var autoSaveToPhotos: Bool {
        didSet { defaults.set(autoSaveToPhotos, forKey: Self.autoSaveKey) }
    }
    /// 进入 App 时自动把剪贴板里的纯文本存成 txt
    @Published var autoCaptureClipboard: Bool {
        didSet { defaults.set(autoCaptureClipboard, forKey: Self.autoClipboardKey) }
    }
    /// 待发送来自剪贴板时，在标题下方说明这批文件从哪来
    @Published private(set) var pendingHint: String = ""

    /// 已经写入系统相册的文件路径。PHAsset 每次保存都会新建一个资源，自动保存和手动
    /// 「存入相册」必须共用这份记录，否则用户点一下按钮相册里就会多出一张一样的照片。
    @Published private(set) var savedPhotoPaths: Set<String> = [] {
        didSet { defaults.set(Array(savedPhotoPaths), forKey: Self.savedPhotosKey) }
    }

    @Published private(set) var sending = false
    @Published private(set) var sendCancelling = false
    @Published private(set) var sendProgress: Double = 0
    @Published private(set) var sendText = ""
    @Published private(set) var sendLargeFile = false

    @Published private(set) var receiving = false
    @Published private(set) var receiveProgress: Double = 0
    @Published private(set) var receiveText = ""
    @Published var receiveConfirmation: ReceiveConfirmation?
    @Published var showingReceiveConfirmation = false
    /// 信任的设备名单（被信任的设备发文件时直接接收）
    @Published private(set) var trustedDevices: [TrustedDevice] = []
    /// 点「接收完成」通知进来时置位：界面收到后打开传输记录并复位
    @Published var openHistoryRequest = false

    @Published private(set) var received: [ReceivedItem] = []
    @Published private(set) var sentRecords: [SentRecord] = []
    @Published private(set) var resultText = ""
    @Published private(set) var resultIsError = false
    @Published private(set) var pendingCount = 0

    @Published var manualError: String?

    private var discovered: [Peer] = []
    private var manual: [Peer] = []
    private var started = false
    private var receiveSessions: [String: ReceiveProgress] = [:]
    private var confirmationQueue: [ReceiveConfirmation] = []
    private var receivedRefreshID = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// 发送期间单独申请的后台时间（跟接收分开放，互不影响）
    private var sendBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    // 从其他 App「用 MoonDrop 打开」进来的文件
    private var pendingURLs: [URL] = []
    private var pendingScopes: [(URL, Bool)] = []
    private var incomingBuffer: [URL] = []
    private var incomingFlushWork: DispatchWorkItem?

    // 剪贴板生成的待发送文件：发出去或取消时删掉
    private var clipboardEntries: [(url: URL, fingerprint: String)] = []
    /// 系统「允许粘贴」提示可能晚于这一次读取，稍后重试
    private var clipboardRetry = 0

    // 发送前临时排队，等用户选完设备再开始
    private var queuedPickedURLs: [URL] = []
    private var pickerForPending = false

    // 从分享扩展回来后自动弹出设备选择，避免用户再进列表里找待发送
    private var autoPickerPending = false
    private var autoPickerTimeout: DispatchWorkItem?

    // 扫描过程中已经放进设备列表的命中数，用来判断哪些是新发现
    private var scanAdded = 0

    init() {
        let defaults = UserDefaults.standard
        let sharedDefaults = UserDefaults(suiteName: Self.appGroupID)
        if let saved = defaults.string(forKey: Self.deviceIDKey) {
            deviceID = saved
        } else if let saved = sharedDefaults?.string(forKey: Self.deviceIDKey) {
            deviceID = saved
            defaults.set(saved, forKey: Self.deviceIDKey)
        } else {
            let generated = UUID().uuidString
            defaults.set(generated, forKey: Self.deviceIDKey)
            deviceID = generated
        }
        // 分享扩展用同一个 ID 过滤掉本机广播
        sharedDefaults?.set(deviceID, forKey: Self.deviceIDKey)

        let rawName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedName = defaults.string(forKey: Self.deviceNameKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let initialName = (savedName?.isEmpty == false) ? savedName! : (rawName.isEmpty ? "iPhone" : rawName)
        deviceName = initialName
        autoSaveToPhotos = defaults.object(forKey: Self.autoSaveKey) as? Bool ?? true
        autoCaptureClipboard = defaults.object(forKey: Self.autoClipboardKey) as? Bool ?? true
        savedPhotoPaths = Set(defaults.stringArray(forKey: Self.savedPhotosKey) ?? [])
        sentRecords = AppModel.loadSentRecords(from: defaults)

        // 属性包装器（@Published）在 self 完全初始化前不能读，这里一律用局部常量
        let fileStore = FileStore()
        store = fileStore
        server = TransferServer(deviceName: initialName, store: fileStore)
        browser = PeerBrowser(ownID: deviceID)

        // 必须在任何 onOpenURL 取回文件之前清，避免误删刚取回的分享副本
        cleanupAbandonedIncoming()
        // 上次没发出去的剪贴板文件已经没用了，待发送队列不跨启动保留
        ClipboardCapture.cleanup()

        browser.onPeersChanged = { [weak self] peers in
            Task { @MainActor in self?.applyDiscovered(peers) }
        }
        server.onProgress = { [weak self] progress in
            Task { @MainActor in self?.handleReceiveProgress(progress) }
        }
        server.onFinished = { [weak self] id, url in
            Task { @MainActor in self?.handleReceived(id: id, url: url) }
        }
        server.onStopped = { [weak self] stopped in
            Task { @MainActor in self?.handleReceiveStopped(stopped) }
        }
        server.onConfirm = { [weak self] confirmation in
            Task { @MainActor in self?.queueReceiveConfirmation(confirmation) }
        }
        server.onConfirmationResolved = { [weak self] batchID in
            Task { @MainActor in self?.removeReceiveConfirmation(batchID: batchID) }
        }
        // 信任过的设备不再逐次确认：手机这一端只负责接收，名单只在本机维护
        server.isTrusted = { confirmation in
            TrustedDeviceStore.shared.isTrusted(deviceID: confirmation.senderID,
                                                senderName: confirmation.senderName)
        }
        wireNotifications()
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                              object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleBecameActive() }
        }
        server.onAutoAccepted = { [weak self] confirmation in
            MobileLog.write("已信任 \(confirmation.senderName)，自动接收")
            Task { @MainActor in
                guard let self else { return }
                if self.receiveConfirmation?.batchID == confirmation.batchID {
                    // 同一个批次已经被信任名单接管，别再弹框
                    self.receiveConfirmation = nil
                    self.showingReceiveConfirmation = false
                }
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        reloadTrustedDevices()

        server.start(preferredPort: 52345) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let port):
                    self.listenPort = port
                    self.browser.advertise(name: self.deviceName, port: port)
                    self.browser.browse()
                    self.refreshReceived()
                case .failure(let error):
                    MobileLog.write("接收服务启动失败：\(error)")
                    self.resultText = moonTF("接收服务启动失败：%@", error.localizedDescription)
                    self.resultIsError = true
                }
            }
        }

        handleForeground()
    }

    /// 回到前台时取回分享扩展暂存的文件。
    /// 另外必须重新广播：系统把 App 挂起时会收回 Bonjour 发布，
    /// 不重发就出现「本机一切正常、别的设备却再也看不到它」。
    func handleForeground() {
        if started, listenPort > 0 {
            browser.restart()
        }
        if ingestSharedFiles() {
            schedulePendingPicker()
        }
        // 每次回到前台都重新给一轮重试预算：上次没点「允许粘贴」，这次还有机会
        clipboardRetry = 0
        captureClipboard()
        // 用户可能换网络了，Wi-Fi 名字跟着更新
        wifi.refresh()
    }

    /// 从 moondrop://incoming 进来：取回文件后直接进入选设备流程。
    func handleSharedLink() {
        _ = ingestSharedFiles()
        guard pendingCount > 0 else { return }
        schedulePendingPicker()
    }

    /// 分享扩展把文件放到 App Group，主 App 启动/回到前台时取回。
    @discardableResult
    func ingestSharedFiles() -> Bool {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: Self.appGroupID
        ) else { return false }

        let pendingRoot = container.appendingPathComponent("Pending", isDirectory: true)
        guard let sessions = try? FileManager.default.contentsOfDirectory(
            at: pendingRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return false }

        var incoming: [URL] = []
        for session in sessions {
            let values = try? session.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }

            let files = (try? FileManager.default.contentsOfDirectory(
                at: session,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []

            let targetDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("MoonDropIncoming", isDirectory: true)
                .appendingPathComponent(session.lastPathComponent, isDirectory: true)
            try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

            for file in files {
                let destination = targetDir.appendingPathComponent(file.lastPathComponent)
                if (try? FileManager.default.moveItem(at: file, to: destination)) != nil {
                    incoming.append(destination)
                }
            }
            try? FileManager.default.removeItem(at: session)
        }

        guard !incoming.isEmpty else { return false }
        let known = Set(pendingURLs.map { $0.standardizedFileURL.path })
        let fresh = incoming.filter { !known.contains($0.standardizedFileURL.path) }
        guard !fresh.isEmpty else { return false }

        pendingURLs.append(contentsOf: fresh)
        pendingCount = pendingURLs.count
        resultText = ""
        resultIsError = false
        MobileLog.write("取回分享文件 \(fresh.count) 个，待发送 \(pendingCount) 个")
        return true
    }

    /// 上次异常退出留下的分享副本，启动时清掉。
    private func cleanupAbandonedIncoming() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoonDropIncoming", isDirectory: true)
        try? FileManager.default.removeItem(at: root)

        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: Self.appGroupID
        ) else { return }
        let pendingRoot = container.appendingPathComponent("Pending", isDirectory: true)
        let items = (try? FileManager.default.contentsOfDirectory(
            at: pendingRoot,
            includingPropertiesForKeys: nil,
            options: []
        )) ?? []
        for item in items where item.lastPathComponent.hasPrefix(".staging-") {
            try? FileManager.default.removeItem(at: item)
        }
    }

    /// 只删除分享扩展复制进来的临时副本，外部 App 的 security-scoped 文件不动。
    private func removeIncomingCopies(of urls: [URL]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoonDropIncoming", isDirectory: true)
            .standardizedFileURL
        var sessions = Set<URL>()
        for url in urls {
            let normalized = url.standardizedFileURL
            guard normalized.path.hasPrefix(root.path + "/") else { continue }
            sessions.insert(normalized.deletingLastPathComponent())
        }
        for session in sessions {
            try? FileManager.default.removeItem(at: session)
            MobileLog.write("清理分享副本 \(session.lastPathComponent)")
        }
    }

    // MARK: - 设备

    private func applyDiscovered(_ list: [Peer]) {
        discovered = list
        mergePeers()
    }

    private func mergePeers() {
        var byEndpoint: [String: Peer] = [:]
        for peer in discovered {
            byEndpoint["\(peer.host):\(peer.port)"] = peer
        }
        for peer in manual where byEndpoint["\(peer.host):\(peer.port)"] == nil {
            byEndpoint["\(peer.host):\(peer.port)"] = peer
        }
        peers = byEndpoint.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        presentPendingPickerIfReady()
    }

    /// 分享文件取回后，等设备出现就直接弹选择器；6 秒内没有设备则明确提示。
    private func schedulePendingPicker() {
        guard pendingCount > 0, !sending else { return }
        autoPickerPending = true
        autoPickerTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.autoPickerPending else { return }
            self.autoPickerPending = false
            guard self.pendingCount > 0 else { return }
            if self.peers.isEmpty {
                self.reportError(moonT("待发送文件已就绪，但没有发现其他设备。请确认对方已打开 MoonDrop。"))
            } else {
                self.sendPending()
            }
        }
        autoPickerTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
        presentPendingPickerIfReady()
    }

    private func presentPendingPickerIfReady() {
        guard autoPickerPending, pendingCount > 0, !sending, !peers.isEmpty else { return }
        autoPickerPending = false
        autoPickerTimeout?.cancel()
        autoPickerTimeout = nil
        MobileLog.write("待发送就绪，自动弹出设备选择")
        sendPending()
    }

    @MainActor
    func addManualPeer(host: String, portText: String, name: String) async -> Bool {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, let port = UInt16(portText), port > 0 else {
            manualError = moonT("请填写有效的 IP 地址和端口")
            return false
        }
        guard let url = URL(string: "http://\(trimmedHost):\(port)/macdrop/ping") else {
            manualError = moonT("地址格式不正确")
            return false
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let reported = object?["device"] as? String
            let reportedType = object?["type"] as? String ?? ""
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let peer = Peer(name: trimmedName.isEmpty ? (reported ?? trimmedHost) : trimmedName,
                            host: trimmedHost,
                            port: port,
                            isManual: true,
                            deviceType: reportedType)
            manual.removeAll { $0.host == trimmedHost && $0.port == port }
            manual.append(peer)
            mergePeers()
            manualError = nil
            return true
        } catch {
            manualError = moonTF("连不上 %@:%d，确认对端已运行且在同一局域网", trimmedHost, Int(port))
            return false
        }
    }

    // MARK: - 本机名称

    /// 自定义本机在别的设备列表里显示的名字
    func rename(to rawName: String) {
        let trimmed = String(rawName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24))
        guard !trimmed.isEmpty else { return }
        guard trimmed != deviceName else { return }
        deviceName = trimmed
        defaults.set(trimmed, forKey: Self.deviceNameKey)
        server.deviceName = trimmed
        if listenPort > 0 {
            browser.advertise(name: trimmed, port: listenPort)
        }
        MobileLog.write("本机改名为 \(trimmed)，已重新广播")
        resultText = moonTF("已改名为「%@」", trimmed)
        resultIsError = false
    }

    // MARK: - 连接自查

    /// 本机局域网地址；为空说明还没连上 Wi-Fi
    var localAddresses: [String] { SubnetScan.localIPv4s() }
    var isAdvertiseLive: Bool { browser.isAdvertiseLive }

    /// Bonjour 之外的兜底：组播被屏蔽的网络里靠这个把设备找回来。
    ///
    /// 扫描是流式的：探测到一台就立刻加进设备列表，界面因此能边扫边显示，
    /// 而不是盯着一个空转的圈等最长 12 秒。
    func scanSubnet() {
        guard !scanning else { return }
        let startedAt = Date()
        scanning = true
        scanFound = 0
        scanSummary = ""
        scanAdded = 0
        MobileLog.write("开始局域网扫描（默认端口 52345）")
        SubnetScan.run(onProgress: { [weak self] progress in
            guard let self else { return }
            self.scanFound = progress.found.count
            // 命中一台就立刻放进列表，设备可以边扫边冒出来
            if progress.found.count > self.scanAdded {
                for hit in progress.found[self.scanAdded...] {
                    self.browser.addDirect(Peer(name: hit.name, host: hit.host,
                                                port: hit.port, isManual: true, isScanned: true,
                                                deviceType: hit.deviceType))
                }
                self.scanAdded = progress.found.count
            }
        }, completion: { [weak self] final in
            guard let self else { return }
            let found = final.found
            self.scanFound = found.count
            // 快网络下扫描转瞬即逝，至少让雷达转起来一小会儿，否则等于没反馈
            let elapsed = Date().timeIntervalSince(startedAt)
            let remaining = max(0, Self.minimumScanDuration - elapsed)
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) {
                self.scanning = false
                self.manualError = nil
                MobileLog.write("扫描命中 \(found.count) 台")
                if found.isEmpty && self.peers.isEmpty {
                    // 真的什么都没有，才值得用错误卡片说明下一步
                    self.resultText = moonT("扫描完成：没有发现设备，网络可能开了客户端隔离")
                    self.resultIsError = true
                } else {
                    self.scanSummary = found.isEmpty
                        ? moonT("扫描完成 · 没有发现新设备")
                        : moonTP("扫描完成 · 本次找到 %d 台设备", found.count)
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.summaryDuration) {
                        self.scanSummary = ""
                    }
                }
            }
        })
    }

    // MARK: - 剪贴板

    /// 进入前台时捕获剪贴板文本：存成 txt，排进待发送队列。
    private func captureClipboard() {
        guard autoCaptureClipboard else { return }
        switch ClipboardCapture.read() {
        case .empty:
            clipboardRetry = 0
        case .denied:
            // 系统还没放行粘贴：用户点「允许粘贴」通常就在几秒内
            scheduleClipboardRetry()
        case .text(let text):
            clipboardRetry = 0
            queueClipboardText(text)
        }
    }

    /// 系统「允许粘贴」提示晚于这一次读取时，过一会儿再试
    private func scheduleClipboardRetry() {
        guard clipboardRetry < Self.clipboardRetryDelays.count else { return }
        let delay = Self.clipboardRetryDelays[clipboardRetry]
        clipboardRetry += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.captureClipboard()
        }
    }

    /// 存成 txt 并排进待发送队列；同一段文本不重复入队
    private func queueClipboardText(_ text: String) {
        let fingerprint = ClipboardCapture.fingerprint(text)
        if clipboardEntries.contains(where: { $0.fingerprint == fingerprint }) { return }
        if let saved = defaults.string(forKey: Self.clipboardHashKey),
           saved == fingerprint,
           let at = defaults.object(forKey: Self.clipboardAtKey) as? Date,
           Date().timeIntervalSince(at) < Self.clipboardRepeatWindow {
            return
        }
        guard let url = ClipboardCapture.writeTextFile(text, prefix: moonT("剪贴板")) else { return }
        clipboardEntries.append((url: url, fingerprint: fingerprint))
        defaults.set(fingerprint, forKey: Self.clipboardHashKey)
        defaults.set(Date(), forKey: Self.clipboardAtKey)
        pendingURLs.append(url)
        pendingCount = pendingURLs.count
        pendingHint = moonT("剪贴板里的文本已存成 txt，请选择接收设备")
        MobileLog.write("已捕获剪贴板文本，待发送 \(pendingCount) 个")
    }

    /// 剪贴板文件发出去或被取消时删掉，别把临时文件留在磁盘上
    private func removeClipboardFiles(in urls: [URL]) {
        let targets = Set(urls.map { $0.standardizedFileURL.path })
        let removed = clipboardEntries.filter { targets.contains($0.url.standardizedFileURL.path) }
        guard !removed.isEmpty else { return }
        for entry in removed {
            try? FileManager.default.removeItem(at: entry.url)
        }
        let removedPaths = Set(removed.map { $0.url.standardizedFileURL.path })
        clipboardEntries.removeAll { removedPaths.contains($0.url.standardizedFileURL.path) }
        if clipboardEntries.isEmpty { pendingHint = "" }
    }

    // MARK: - 发送

    /// 选完文件先弹设备选择器；真正发送在 choosePeer 里。
    /// 从设备行进入时已经确定了目标，直接开传。
    func requestSend(urls: [URL], to peer: Peer? = nil) {
        guard !urls.isEmpty, !sending else { return }
        if let peer {
            send(urls: urls, to: peer, scopes: nil)
            return
        }
        guard !peers.isEmpty else {
            reportError(moonT("没有可用设备"))
            return
        }
        queuedPickedURLs = urls
        pickerForPending = false
        showingDevicePicker = true
    }

    func choosePeer(_ peer: Peer) {
        showingDevicePicker = false
        if pickerForPending {
            pickerForPending = false
            sendPending(to: peer)
            return
        }
        let urls = queuedPickedURLs
        queuedPickedURLs = []
        guard !urls.isEmpty else { return }
        send(urls: urls, to: peer, scopes: nil)
    }

    func cancelDevicePicker() {
        pickerForPending = false
        queuedPickedURLs = []
        autoPickerPending = false
        autoPickerTimeout?.cancel()
        autoPickerTimeout = nil
    }

    /// 其他 App 通过「用 MoonDrop 打开」传进来的文件。
    /// 多文件可能分多次回调，先短暂聚合再处理。
    func handleIncoming(urls: [URL]) {
        guard !urls.isEmpty else { return }
        incomingBuffer.append(contentsOf: urls)
        incomingFlushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flushIncoming() }
        incomingFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func flushIncoming() {
        let urls = incomingBuffer
        incomingBuffer = []
        guard !urls.isEmpty else { return }

        MobileLog.write("收到外部文件：\(urls.map { $0.lastPathComponent }.joined(separator: ", "))")
        for url in urls {
            let started = url.startAccessingSecurityScopedResource()
            pendingScopes.append((url, started))
            pendingURLs.append(url)
        }
        pendingCount = pendingURLs.count
        resultText = ""
        resultIsError = false
        schedulePendingPicker()
    }

    func sendPending() {
        guard !pendingURLs.isEmpty, !sending else { return }
        guard !peers.isEmpty else {
            reportError(moonT("没有可用设备"))
            return
        }
        queuedPickedURLs = []
        pickerForPending = true
        showingDevicePicker = true
    }

    private func sendPending(to peer: Peer) {
        guard !pendingURLs.isEmpty, !sending else { return }
        let urls = pendingURLs
        let scopes = pendingScopes
        pendingURLs = []
        pendingScopes = []
        pendingCount = 0
        send(urls: urls, to: peer, scopes: scopes) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success:
                    // 发送成功后删掉分享扩展复制进来的临时副本
                    self.removeIncomingCopies(of: urls)
                    self.removeClipboardFiles(in: urls)
                    MobileLog.write("待发送已清空（\(urls.count) 个）")
                case .failure:
                    // 失败就把文件放回待发送，用户可以直接重试
                    let known = Set(self.pendingURLs.map { $0.standardizedFileURL.path })
                    let restored = urls.filter { !known.contains($0.standardizedFileURL.path) }
                    self.pendingURLs = restored + self.pendingURLs
                    self.pendingScopes = scopes + self.pendingScopes
                    self.pendingCount = self.pendingURLs.count
                }
            }
        }
    }

    func cancelPending() {
        for (url, started) in pendingScopes where started {
            url.stopAccessingSecurityScopedResource()
        }
        removeIncomingCopies(of: pendingURLs)
        removeClipboardFiles(in: pendingURLs)
        // 取消就是不要了：同一段文本下次回到前台还能重新捕获
        defaults.removeObject(forKey: Self.clipboardHashKey)
        defaults.removeObject(forKey: Self.clipboardAtKey)
        pendingScopes = []
        pendingURLs = []
        pendingCount = 0
        pendingHint = ""
        autoPickerPending = false
        autoPickerTimeout?.cancel()
        autoPickerTimeout = nil
        resultText = moonT("已取消")
        resultIsError = false
    }

    private func send(urls: [URL], to peer: Peer, scopes: [(URL, Bool)]?,
                      onFinish: ((Result<Void, Error>) -> Void)? = nil) {
        guard !sending else { return }

        let accesses = scopes ?? urls.map { ($0, $0.startAccessingSecurityScopedResource()) }
        let files = store.expandForSending(urls: urls)
        guard !files.isEmpty else {
            for (url, started) in accesses where started {
                url.stopAccessingSecurityScopedResource()
            }
            reportError(moonT("没有可发送的文件"))
            onFinish?(.failure(NSError(domain: "MoonDropMobile", code: 500,
                                      userInfo: [NSLocalizedDescriptionKey: moonT("没有可发送的文件")])))
            return
        }

        let totalBytes = files.reduce(Int64(0)) { $0 + $1.size }
        sending = true
        sendCancelling = false
        sendProgress = 0
        sendText = moonT("准备发送…")
        sendLargeFile = totalBytes > 100 * 1024 * 1024
        resultText = ""
        resultIsError = false
        scanSummary = ""

        // 大文件要跑几十秒到几分钟：这期间别让屏幕自动锁屏，
        // 也争取一点后台时间，避免用户切一下 App 回来发现传输已经断了
        UIApplication.shared.isIdleTimerDisabled = true
        beginSendBackgroundTask()

        client.send(files: files, to: peer, senderName: deviceName, senderID: deviceID,
                    progress: { [weak self] sent, total, name in
            Task { @MainActor in
                guard let self else { return }
                guard !self.sendCancelling else { return }
                // 并发时回调可能乱序到达，进度只增不减
                let fraction = total > 0 ? Double(sent) / Double(total) : 0
                self.sendProgress = max(self.sendProgress, fraction)
                self.sendText = moonTF("发送中 %d%% · %@", Int(self.sendProgress * 100), name)
            }
        }, completion: { [weak self] result in
            for (url, started) in accesses where started {
                url.stopAccessingSecurityScopedResource()
            }
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = false
                guard let self else { return }
                self.endSendBackgroundTask()
                self.sending = false
                self.sendCancelling = false
                self.sendLargeFile = false
                switch result {
                case .success:
                    self.sendProgress = 1
                    self.sendText = ""
                    self.resultText = moonTP("已发送 %d 个文件到 %@", files.count, peer.name)
                    self.resultIsError = false
                    self.recordSent(names: files.map { $0.relativePath },
                                    target: peer.name, size: totalBytes)
                case .failure(let error):
                    self.sendText = ""
                    let ns = error as NSError
                    let cancelled = error is CancellationError
                        || (error as? URLError)?.code == .cancelled
                        || ns.code == NSUserCancelledError
                    if error is ReceiverCancelledError {
                        self.resultText = moonT("接收方已取消接收")
                        self.resultIsError = false
                    } else if cancelled {
                        self.resultText = moonT("已取消发送")
                        self.resultIsError = false
                    } else {
                        self.resultText = moonTF("发送失败：%@", error.localizedDescription)
                        self.resultIsError = true
                    }
                }
                onFinish?(result)
            }
        })
    }

    func reportError(_ message: String) {
        resultText = message
        resultIsError = true
    }

    /// 结果条 5 秒（失败 8 秒）后自动收起；只清掉同一条，避免误删新结果
    func dismissResult(expected text: String) {
        guard resultText == text else { return }
        resultText = ""
    }

    // MARK: - 接收

    private func handleReceiveProgress(_ progress: ReceiveProgress) {
        receiveSessions[progress.id] = progress
        updateReceiveState()
        scanSummary = ""
    }

    private func handleReceived(id: String, url: URL) {
        receiveSessions.removeValue(forKey: id)
        updateReceiveState()
        resultText = moonTF("已接收：%@", url.lastPathComponent)
        resultIsError = false
        refreshReceived()
        // 不在前台时补一条通知，点进去就是传输记录
        NotificationBridge.shared.showReceived(name: url.lastPathComponent)
        if autoSaveToPhotos, PhotoSaver.isMedia(url) {
            PhotoSaver.save(url) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success:
                    self.markSavedToPhotos(url)
                    self.resultText = moonTF("已接收并存入相册：%@", url.lastPathComponent)
                    self.resultIsError = false
                case .failure(let error):
                    self.resultText = moonTF("已接收，但存入相册失败：%@", error.localizedDescription)
                    self.resultIsError = true
                }
            }
        }
    }

    func didSaveToPhotos(_ item: ReceivedItem) -> Bool {
        savedPhotoPaths.contains(item.url.path)
    }

    private func markSavedToPhotos(_ url: URL) {
        savedPhotoPaths.insert(url.path)
    }

    /// 手动把已接收的图片/视频存进相册；已经存过的直接拒绝，避免重复插入 PHAsset
    func saveToPhotos(_ item: ReceivedItem) {
        guard !didSaveToPhotos(item) else {
            resultText = moonTF("已经在相册里了：%@", item.name)
            resultIsError = false
            return
        }
        PhotoSaver.save(item.url) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.markSavedToPhotos(item.url)
                self.resultText = moonTF("已存入相册：%@", item.name)
                self.resultIsError = false
            case .failure(let error):
                self.reportError(error.localizedDescription)
            }
        }
    }

    private func handleReceiveStopped(_ stopped: ReceiveStopped) {
        receiveSessions.removeValue(forKey: stopped.id)
        updateReceiveState()
        if stopped.reason == "已取消接收" {
            resultText = moonTF("已取消接收：%@", stopped.name)
            resultIsError = false
        } else if stopped.reason == "发送方已取消" {
            resultText = moonTF("发送方已取消接收：%@", stopped.name)
            resultIsError = false
        } else {
            resultText = moonTF("%@：%@", stopped.reason, stopped.name)
            resultIsError = true
        }
    }

    private func updateReceiveState() {
        let sessions = Array(receiveSessions.values)
        let received = sessions.reduce(Int64(0)) { $0 + $1.received }
        let total = sessions.reduce(Int64(0)) { $0 + $1.total }
        receiving = !sessions.isEmpty
        receiveProgress = total > 0 ? min(1, Double(received) / Double(total)) : (sessions.isEmpty ? 1 : 0)
        receiveText = sessions.isEmpty ? "" : moonTF("接收中 %d%% · %d 个文件", Int(receiveProgress * 100), sessions.count)
        if sessions.isEmpty { endBackgroundTask() } else { beginBackgroundTaskIfNeeded() }
    }

    private func queueReceiveConfirmation(_ confirmation: ReceiveConfirmation) {
        guard !confirmationQueue.contains(where: { $0.batchID == confirmation.batchID }) else { return }
        confirmationQueue.append(confirmation)
        // 不在前台时用通知确认，用户不用打开 App 就能接
        NotificationBridge.shared.showConfirmation(batchID: confirmation.batchID,
                                                   senderName: confirmation.senderName,
                                                   fileCount: confirmation.fileCount,
                                                   totalBytes: confirmation.totalBytes,
                                                   firstName: confirmation.firstName)
        presentNextReceiveConfirmation()
    }

    private func presentNextReceiveConfirmation() {
        guard !showingReceiveConfirmation, let next = confirmationQueue.first else { return }
        receiveConfirmation = next
        showingReceiveConfirmation = true
    }

    /// 请求被处理、被拒绝或因对方放弃而失效时，先收起弹窗再考虑下一个，
    /// 否则一个已经作废的弹窗会留在屏幕上，用户点了也没有任何反应。
    private func removeReceiveConfirmation(batchID: String) {
        confirmationQueue.removeAll { $0.batchID == batchID }
        guard receiveConfirmation?.batchID == batchID else { return }
        showingReceiveConfirmation = false
        receiveConfirmation = nil
        DispatchQueue.main.async { [weak self] in
            self?.presentNextReceiveConfirmation()
        }
    }

    /// 从通知直接处理某个批次：不依赖界面当前展示的是哪一个
    func resolveConfirmation(batchID: String, accepted: Bool) {
        MobileLog.write("通知操作 accepted=\(accepted) batch=\(batchID.prefix(8))")
        server.resolveConfirmation(batchID: batchID, accepted: accepted)
        removeReceiveConfirmation(batchID: batchID)
        NotificationBridge.shared.dismissConfirmation(batchID: batchID)
    }

    private func wireNotifications() {
        NotificationBridge.shared.onResolve = { [weak self] batchID, accepted in
            Task { @MainActor in self?.resolveConfirmation(batchID: batchID, accepted: accepted) }
        }
        NotificationBridge.shared.onOpenHistory = { [weak self] in
            Task { @MainActor in self?.openHistoryRequest = true }
        }
    }

    private func handleBecameActive() {
        // 回到前台由界面弹框接手，通知不必继续挂着
        NotificationBridge.shared.dismissAllConfirmations()
    }

    func resolveReceiveConfirmation(accepted: Bool, trustSender: Bool = false) {
        guard let confirmation = receiveConfirmation else {
            MobileLog.write("确认失败：当前没有待处理请求")
            return
        }
        MobileLog.write("用户选择 accepted=\(accepted) trust=\(trustSender) batch=\(confirmation.batchID.prefix(8))")
        if accepted && trustSender {
            TrustedDeviceStore.shared.trust(deviceID: confirmation.senderID,
                                            senderName: confirmation.senderName)
            reloadTrustedDevices()
        }
        server.resolveConfirmation(batchID: confirmation.batchID, accepted: accepted)
        removeReceiveConfirmation(batchID: confirmation.batchID)
        NotificationBridge.shared.dismissConfirmation(batchID: confirmation.batchID)
    }

    // MARK: - 信任的设备

    func reloadTrustedDevices() {
        trustedDevices = TrustedDeviceStore.shared.all
    }

    func revokeTrust(_ device: TrustedDevice) {
        TrustedDeviceStore.shared.revoke(key: device.key)
        reloadTrustedDevices()
        resultText = moonTF("已取消信任「%@」", device.name)
        resultIsError = false
    }

    func cancelSending() {
        guard sending, !sendCancelling else { return }
        sendCancelling = true
        sendText = moonT("正在取消…")
        client.cancel()
    }

    /// 接收端主动取消当前所有接收
    func cancelReceiving() {
        guard receiving else { return }
        server.cancelActiveReceives()
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "MoonDropReceive") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func beginSendBackgroundTask() {
        guard sendBackgroundTask == .invalid else { return }
        sendBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "MoonDropSend") { [weak self] in
            Task { @MainActor in self?.endSendBackgroundTask() }
        }
    }

    private func endSendBackgroundTask() {
        guard sendBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(sendBackgroundTask)
        sendBackgroundTask = .invalid
    }

    // MARK: - 已接收文件

    func refreshReceived() {
        receivedRefreshID += 1
        let refreshID = receivedRefreshID
        let store = self.store
        DispatchQueue.global(qos: .userInitiated).async {
            let items = store.receivedItems()
            Task { @MainActor in
                guard refreshID == self.receivedRefreshID else { return }
                self.received = items
            }
        }
    }

    func deleteItems(at offsets: IndexSet) {
        for index in offsets {
            savedPhotoPaths.remove(received[index].url.path)
            try? FileManager.default.removeItem(at: received[index].url)
        }
        refreshReceived()
    }

    /// 单条删除：记录按天分组后 IndexSet 对不上，用条目本身定位
    func delete(_ item: ReceivedItem) {
        savedPhotoPaths.remove(item.url.path)
        try? FileManager.default.removeItem(at: item.url)
        refreshReceived()
    }

    /// 清空已接收：删掉文件本身，只留空列表
    func clearReceived() {
        savedPhotoPaths = []
        store.clearReceived()
        refreshReceived()
    }

    // MARK: - 已发送记录

    private static func loadSentRecords(from defaults: UserDefaults) -> [SentRecord] {
        guard let data = defaults.data(forKey: sentKey),
              let records = try? JSONDecoder().decode([SentRecord].self, from: data)
        else { return [] }
        return records
    }

    private func persistSentRecords() {
        if let data = try? JSONEncoder().encode(sentRecords) {
            defaults.set(data, forKey: Self.sentKey)
        }
    }

    /// 记一笔发送成功的流水
    func recordSent(names: [String], target: String, size: Int64) {
        let record = SentRecord(names: names, target: target, size: size, date: Date())
        sentRecords.insert(record, at: 0)
        if sentRecords.count > 200 {
            sentRecords.removeLast(sentRecords.count - 200)
        }
        persistSentRecords()
        MobileLog.write("记录发送：\(names.count) 个文件 → \(target)")
    }

    /// 只清流水，文件本身不动
    func clearSentRecords() {
        sentRecords.removeAll()
        persistSentRecords()
    }

    // MARK: - 从相册发送

    /// 相册里选中的图片/视频：先落成临时文件，再走原来的发送流程
    func sendFromAlbum(_ items: [PhotosPickerItem], to peer: Peer? = nil) {
        guard !items.isEmpty else { return }
        Task {
            var urls: [URL] = []
            for item in items {
                if let media = try? await item.loadTransferable(type: PickedMedia.self) {
                    urls.append(media.url)
                    continue
                }
                // 兜底：拿不到文件就按图片数据处理
                guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
                let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent(moonTF("相册-%@.%@", UUID().uuidString, ext))
                do {
                    try data.write(to: dest)
                    urls.append(dest)
                } catch {
                    continue
                }
            }
            guard !urls.isEmpty else {
                reportError(moonT("没能读取所选照片"))
                return
            }
            requestSend(urls: urls, to: peer)
        }
    }
}
