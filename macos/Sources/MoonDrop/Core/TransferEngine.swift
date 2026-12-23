import Foundation

/// 单个待传输的文件
struct FileItem: Identifiable {
    let id = UUID()
    var url: URL
    var relativePath: String
    var size: Int64

    var isDirectory: Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        return isDir.boolValue
    }
}

struct TransferProgress {
    var sentBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var currentFile: String = ""
    /// 非传输中的阶段提示（如「正在等待对端唤醒…」「等待对方确认接收…」）；有字节流动时自动回到百分比
    var statusNote: String = ""

    var fraction: Double {
        totalBytes > 0 ? Double(sentBytes) / Double(totalBytes) : 0
    }
}

/// 一次发送的控制句柄：调用 cancel() 立即中断并通知接收端清理会话。
final class SendHandle {
    fileprivate let control: SendControl

    fileprivate init(control: SendControl) {
        self.control = control
    }

    func cancel() {
        control.cancel()
    }
}

/// 单次发送的取消状态：记录在途的 URLSessionTask，取消时一并取消。
final class SendControl {
    private let lock = NSLock()
    private var cancelled = false
    private var completed = false
    private var tasks: [URLSessionTask] = []

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// 登记一个在途任务；若已取消则立刻取消该任务并返回 false。
    func register(_ task: URLSessionTask) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            task.cancel()
            return false
        }
        tasks.append(task)
        lock.unlock()
        return true
    }

    func unregister(_ task: URLSessionTask) {
        lock.lock()
        tasks.removeAll { $0 === task }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        if cancelled {
            lock.unlock()
            return
        }
        cancelled = true
        let active = tasks
        tasks.removeAll()
        lock.unlock()
        for task in active { task.cancel() }
    }

    /// 保证完成回调只触发一次
    func finishOnce(_ body: () -> Void) {
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        body()
    }
}

/// 负责：接收端落盘 + 发送端推送。
final class TransferEngine {

    static let shared = TransferEngine()

    private let chunkSize = 2 * 1024 * 1024
    private let fm = FileManager.default
    private let lock = NSLock()
    private var staging: [String: URL] = [:]   // transferID -> 临时文件

    // MARK: - 接收端

    /// 开始一次接收，创建临时文件
    func beginReceive(transferID: String, fileName: String, total: Int64) throws {
        let dir = stagingDir()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // 传输 ID 做随机前缀，避免并发同名冲突
        let safe = sanitize(fileName)
        let tmp = dir.appendingPathComponent("\(transferID)__\(safe)")
        if fm.fileExists(atPath: tmp.path) {
            try fm.removeItem(at: tmp)
        }
        fm.createFile(atPath: tmp.path, contents: nil)
        lock.lock(); staging[transferID] = tmp; lock.unlock()
    }

    /// 写入一个分块
    func appendChunk(transferID: String, offset: Int64, data: Data) throws {
        lock.lock()
        let url = staging[transferID]
        lock.unlock()
        guard let url else { throw NSError(domain: "MoonDrop", code: 404,
                                            userInfo: [NSLocalizedDescriptionKey: "未知传输 ID"]) }
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        try fh.write(contentsOf: data)
    }

    /// 完成并原子移动到目标目录。返回最终路径。
    /// expectedSize 不为空时先校验落盘字节数，不完整就报错并删掉半截文件。
    @discardableResult
    func finishReceive(transferID: String, fileName: String, relativePath: String?,
                       rootName: String?, expectedSize: Int64? = nil) throws -> URL {
        lock.lock()
        let tmp = staging.removeValue(forKey: transferID)
        lock.unlock()
        guard let tmp else {
            throw NSError(domain: "MoonDrop", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "未知传输 ID"])
        }

        if let expectedSize {
            let attrs = try? fm.attributesOfItem(atPath: tmp.path)
            let got = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
            guard got == expectedSize else {
                try? fm.removeItem(at: tmp)
                throw NSError(domain: "MoonDrop", code: 500, userInfo: [
                    NSLocalizedDescriptionKey: "文件不完整：已收 \(got) / \(expectedSize) 字节"
                ])
            }
        }

        let base = Config.shared.downloadURL
        try fm.createDirectory(at: base, withIntermediateDirectories: true)

        // 目录拖放：按相对路径还原目录结构；老发送端只带 root 时退回顶层目录
        var targetDir = base
        for component in relativeDirectories(path: relativePath, root: rootName) {
            targetDir.appendPathComponent(component, isDirectory: true)
        }
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let dest = uniqueURL(in: targetDir, name: sanitize(fileName))
        try fm.moveItem(at: tmp, to: dest)
        return dest
    }

    func cancelReceive(transferID: String) {
        lock.lock()
        let url = staging.removeValue(forKey: transferID)
        lock.unlock()
        if let url { try? fm.removeItem(at: url) }
    }

    // MARK: - 发送端

    /// 一次建立多少个接收会话。
    ///
    /// 接收端同时在收的文件数有上限（8，见 AppDelegate 的 pendingMeta 上限），
    /// 一次把几十个文件的会话全建起来会撞上上限，被拒后整个传输失败。
    /// 改成「建一批 → 传完这批（finish 会让接收端释放会话）→ 再建下一批」，
    /// 任意数量的文件都能发，而且不用改协议、对旧版本接收端同样有效。
    /// 取 4：既能撑满分块并发，又给对方留一半余量给其它发送方。
    private static let sessionWaveSize = 4

    /// 对方忙（同时在收的文件太多）时的重试间隔
    private static let busyRetryInterval: TimeInterval = 0.3
    /// 对方忙时最多重试多久（对方传完一个文件就会释放一个会话）
    private static let busyRetryTimeout: TimeInterval = 30
    /// 建立会话时对方连不通（后台被冻结/短暂休眠）的唤醒等待窗口；窗口内可取消，超时再判离线
    private static let wakeRetryTimeout: TimeInterval = 90

    /// 一次 begin 的结果
    private enum BeginState {
        case accepted   // 200：会话已建立
        case pending    // 202：等对方确认
        case busy       // 429：对方同时在收的文件太多，稍后重试
    }

    /// 把一批文件推送到对端：先为每个文件建会话，再分块并发发送。
    /// 分块自带偏移，接收端按偏移随机写，所以同一文件的块可以乱序到达。
    @discardableResult
    func send(items: [FileItem],
              to peer: Peer,
              progress: @escaping (TransferProgress) -> Void,
              completion: @escaping (Result<Void, Error>) -> Void) -> SendHandle {
        let control = SendControl()
        let handle = SendHandle(control: control)

        // 首选地址（局域网 IP）连不通时，依次尝试同一台设备的其它地址
        let bases = ([peer.host] + peer.alternatives).map {
            "http://\(Self.formatHost($0)):\(peer.port)"
        }
        let total = items.reduce(Int64(0)) { $0 + $1.size }
        let batchID = UUID().uuidString
        let tracker = SendProgressTracker()

        func finish(_ result: Result<Void, Error>) {
            control.finishOnce {
                completion(result)
            }
        }

        var initial = TransferProgress()
        initial.totalBytes = total
        progress(initial)

        func report(bytes: Int64, file: String) {
            tracker.add(bytes, file: file)
            DispatchQueue.main.async {
                // 读当前累计值而不是回调里的快照：
                // 并发时两个分块的回调可能乱序进主队列，用旧快照会让进度条回退
                let snapshot = tracker.snapshot()
                var state = TransferProgress()
                state.totalBytes = total
                state.sentBytes = snapshot.sent
                state.currentFile = snapshot.current
                progress(state)
            }
        }

        func reportStatus(_ note: String) {
            DispatchQueue.main.async {
                let snapshot = tracker.snapshot()
                var state = TransferProgress()
                state.totalBytes = total
                state.sentBytes = snapshot.sent
                state.currentFile = snapshot.current
                state.statusNote = note
                progress(state)
            }
        }

        // 已建立的所有会话；中途失败或用户取消时统一 abort，不给接收端留下占位的会话
        let openedLock = NSLock()
        var opened: [SendSession] = []
        func remember(_ session: SendSession) {
            openedLock.lock()
            opened.append(session)
            openedLock.unlock()
        }
        func abortAll() {
            openedLock.lock()
            let sessions = opened
            openedLock.unlock()
            for session in sessions { TransferEngine.abort(transferID: session.transferID, baseURL: session.base) }
        }

        var nextIndex = 0

        /// 逐个建立这一批文件的会话；有一个失败就整体失败
        func announceWave(_ wave: [FileItem], onReady: @escaping ([SendSession]) -> Void) {
            var waveSessions: [SendSession] = []
            func step(_ index: Int) {
                guard !control.isCancelled else {
                    abortAll()
                    finish(.failure(TransferEngine.cancelledError()))
                    return
                }
                guard index < wave.count else { onReady(waveSessions); return }
                let item = wave[index]
                let transferID = UUID().uuidString
                // 目录拖放：把最外层目录名告诉接收端，让它保持目录结构
                let rootName = item.relativePath.contains("/")
                    ? String(item.relativePath.split(separator: "/").first ?? "")
                    : nil

                announce(bases: bases, transferID: transferID, fileName: item.url.lastPathComponent,
                         relPath: item.relativePath, total: item.size, rootName: rootName,
                         batchID: batchID, fileCount: items.count, batchBytes: total,
                         control: control, onStatus: reportStatus) { result in
                    if control.isCancelled {
                        abortAll()
                        finish(.failure(TransferEngine.cancelledError()))
                        return
                    }
                    switch result {
                    case .failure(let error):
                        NSLog("%@", "[MoonDrop] 发送失败 \(item.url.lastPathComponent): \(error)")
                        abortAll()
                        finish(.failure(error))
                    case .success(let base):
                        let session = SendSession(item: item, transferID: transferID, base: base)
                        remember(session)
                        waveSessions.append(session)
                        step(index + 1)
                    }
                }
            }
            step(0)
        }

        /// 一批一批地发：每批先建会话，再把这批文件传完
        /// （每个文件 finish 后接收端就会释放它的会话槽位）
        func sendWave() {
            guard !control.isCancelled else {
                abortAll()
                finish(.failure(TransferEngine.cancelledError()))
                return
            }
            guard nextIndex < items.count else {
                finish(.success(()))
                return
            }
            let end = min(nextIndex + TransferEngine.sessionWaveSize, items.count)
            let wave = Array(items[nextIndex..<end])
            nextIndex = end
            announceWave(wave) { waveSessions in
                guard !control.isCancelled else {
                    abortAll()
                    finish(.failure(TransferEngine.cancelledError()))
                    return
                }
                // 挪到后台队列跑：announceWave 的回调多半在 URLSession 的回调队列上，
                // 那条队列是串行的，这上面不能有阻塞等网络回调的调用
                DispatchQueue.global().async {
                    self.runParallelSend(sessions: waveSessions, report: report, control: control) { result in
                        if control.isCancelled {
                            abortAll()
                            finish(.failure(TransferEngine.cancelledError()))
                            return
                        }
                        switch result {
                        case .failure(let error):
                            abortAll()
                            finish(.failure(error))
                        case .success:
                            sendWave()
                        }
                    }
                }
            }
        }
        sendWave()
        return handle
    }

    /// 并发发送所有分块；某个文件的最后一块发完后再给它发 finish。
    private func runParallelSend(sessions: [SendSession],
                                 report: @escaping (Int64, String) -> Void,
                                 control: SendControl,
                                 completion: @escaping (Result<Void, Error>) -> Void) {
        guard !sessions.isEmpty else {
            completion(.success(()))
            return
        }

        var works: [ChunkWork] = []
        var perFile: [Int] = []
        for (index, session) in sessions.enumerated() {
            let count = Int((session.item.size + Int64(chunkSize) - 1) / Int64(chunkSize))
            perFile.append(count)
            var offset: Int64 = 0
            for _ in 0..<count {
                let length = Int(min(Int64(chunkSize), session.item.size - offset))
                works.append(ChunkWork(sessionIndex: index, offset: offset, length: length))
                offset += Int64(chunkSize)
            }
        }

        // 空文件没有分块可发，但 begin 已经建好会话了，差一个 finish。
        // 这个 finish 必须交给工作线程去做，不能在调用方线程里阻塞等网络回调：
        // 调用方多半正跑在 URLSession 的回调队列上，那条队列是串行的，
        // 在回调里阻塞等另一个请求的回调会直接死锁（收发都卡住）。
        for (index, _) in sessions.enumerated() where perFile[index] == 0 {
            works.append(ChunkWork(sessionIndex: index, offset: 0, length: 0))
        }

        let queue = ChunkQueue(works)
        let remaining = RemainingCounter(perFile)
        let failure = FailureBox()
        let group = DispatchGroup()
        let workers = DispatchQueue(label: "com.macdrop.send.workers", attributes: .concurrent)
        let workerCount = min(Config.parallelChunks, max(1, works.count))

        for _ in 0..<workerCount {
            workers.async(group: group) {
                while true {
                    if control.isCancelled { failure.set(TransferEngine.cancelledError()); return }
                    if failure.hasValue { return }
                    guard let work = queue.next() else { return }
                    let session = sessions[work.sessionIndex]
                    do {
                        if work.length == 0 {
                            // 空文件：没有分块，会话已建好，直接收尾
                            try TransferEngine.postFinish(baseURL: session.base,
                                                         transferID: session.transferID,
                                                         control: control)
                            continue
                        }
                        let data = try TransferEngine.readChunk(at: session.item.url,
                                                             offset: work.offset,
                                                             length: Int64(work.length))
                        if control.isCancelled { throw TransferEngine.cancelledError() }
                        try TransferEngine.postChunk(baseURL: session.base, transferID: session.transferID,
                                                    offset: work.offset, data: data,
                                                    control: control)
                        report(Int64(data.count), session.item.url.lastPathComponent)
                        if remaining.finishOne(work.sessionIndex) {
                            try TransferEngine.postFinish(baseURL: session.base, transferID: session.transferID,
                                                         control: control)
                        }
                    } catch {
                        failure.set(control.isCancelled ? TransferEngine.cancelledError() : error)
                        return
                    }
                }
            }
        }

        group.notify(queue: .main) {
            if control.isCancelled {
                completion(.failure(TransferEngine.cancelledError()))
            } else if let error = failure.value {
                NSLog("%@", "[MoonDrop] 上传中断: \(error)")
                // 会话由调用方统一 abort（它知道所有批次建了哪些会话）
                completion(.failure(error))
            } else {
                completion(.success(()))
            }
        }
    }

    private struct SendSession {
        let item: FileItem
        let transferID: String
        /// 实际连通的地址（首选地址失败时可能是备选地址）
        let base: String
    }

    private struct ChunkWork {
        let sessionIndex: Int
        let offset: Int64
        /// 0 表示空文件：没有分块，会话建好后直接收尾
        let length: Int
    }

    /// 线程安全的累计进度
    private final class SendProgressTracker {
        private let lock = NSLock()
        private var sent: Int64 = 0
        private var current: String = ""

        func add(_ bytes: Int64, file: String) {
            lock.lock()
            defer { lock.unlock() }
            sent += bytes
            current = file
        }

        /// 当前累计值（单调递增）
        func snapshot() -> (sent: Int64, current: String) {
            lock.lock()
            defer { lock.unlock() }
            return (sent, current)
        }
    }

    private final class ChunkQueue {
        private let lock = NSLock()
        private let works: [ChunkWork]
        private var index = 0

        init(_ works: [ChunkWork]) { self.works = works }

        func next() -> ChunkWork? {
            lock.lock()
            defer { lock.unlock() }
            guard index < works.count else { return nil }
            let work = works[index]
            index += 1
            return work
        }
    }

    /// 每个文件还剩多少块没发完
    private final class RemainingCounter {
        private let lock = NSLock()
        private var counts: [Int]

        init(_ counts: [Int]) { self.counts = counts }

        /// 返回 true 表示该文件的块已全部发完
        func finishOne(_ index: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard index < counts.count, counts[index] > 0 else { return false }
            counts[index] -= 1
            return counts[index] == 0
        }
    }

    /// 线程安全的错误容器
    private final class ErrorBox {
        private let lock = NSLock()
        private var error: Error?

        func set(_ error: Error) {
            lock.lock()
            self.error = error
            lock.unlock()
        }

        var value: Error? {
            lock.lock()
            defer { lock.unlock() }
            return error
        }
    }

    private final class FailureBox {
        private let lock = NSLock()
        private var error: Error?

        var hasValue: Bool {
            lock.lock(); defer { lock.unlock() }
            return error != nil
        }

        var value: Error? {
            lock.lock(); defer { lock.unlock() }
            return error
        }

        func set(_ error: Error) {
            lock.lock()
            self.error = error
            lock.unlock()
        }
    }

    /// 依次尝试各地址；全部失败再整体重试一轮
    /// （对端刚被唤醒时，第一次连接常被直接丢弃）
    private func announce(bases: [String], transferID: String, fileName: String, relPath: String,
                          total: Int64, rootName: String?, batchID: String, fileCount: Int, batchBytes: Int64,
                          control: SendControl,
                          onStatus: @escaping (String) -> Void = { _ in },
                          completion: @escaping (Result<String, Error>) -> Void) {
        let lastError = ErrorBox()
        // 首选地址（通常是可路由的 IPv4）的错误更有诊断价值；
        // 备选的 IPv6/AWDL 地址失败得早，别让它盖住真正原因
        let firstError = ErrorBox()
        // 对方忙（同时在收的文件太多）时的等待上限
        let busyDeadline = Date().addingTimeInterval(TransferEngine.busyRetryTimeout)
        // 手机后台被 ROM 冻结时，闹钟自检会在窗口内把进程解冻；给它留一段可取消的等待时间
        let wakeDeadline = Date().addingTimeInterval(TransferEngine.wakeRetryTimeout)
        var wakeRounds = 0

        func attempt(_ index: Int, round: Int) {
            guard !control.isCancelled else {
                completion(.failure(TransferEngine.cancelledError()))
                return
            }
            guard index < bases.count else {
                guard Date() < wakeDeadline else {
                    let raw = firstError.value ?? lastError.value ?? URLError(.badURL)
                    completion(.failure(TransferEngine.makeError(raw, waitedForWake: true)))
                    return
                }
                wakeRounds += 1
                let delay: TimeInterval = round == 0 ? 0.6 : (round < 4 ? 1.5 : 2.5)
                onStatus("正在等待对端唤醒/响应…")
                Logger.write("对端暂未连通，\(String(format: "%.1f", delay)) 秒后继续尝试（第 \(wakeRounds) 轮，唤醒等待窗口内）")
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                    guard !control.isCancelled else {
                        completion(.failure(TransferEngine.cancelledError()))
                        return
                    }
                    guard Date() < wakeDeadline else {
                        let raw = firstError.value ?? lastError.value ?? URLError(.timedOut)
                        completion(.failure(TransferEngine.makeError(raw, waitedForWake: true)))
                        return
                    }
                    attempt(0, round: round + 1)
                }
                return
            }
            let base = bases[index]
            Logger.write("尝试连接 \(base)")
            announceOnce(transferID: transferID, fileName: fileName,
                         relPath: relPath, total: total, rootName: rootName, batchID: batchID,
                         fileCount: fileCount, batchBytes: batchBytes, baseURL: base,
                         control: control) { result in
                if control.isCancelled {
                    completion(.failure(TransferEngine.cancelledError()))
                    return
                }
                switch result {
                case .success(let state):
                    switch state {
                    case .accepted:
                        completion(.success(base))
                    case .pending:
                        onStatus("等待对方确认接收…")
                        self.awaitAcceptance(transferID: transferID, fileName: fileName, relPath: relPath,
                                             total: total, rootName: rootName, batchID: batchID,
                                             fileCount: fileCount, batchBytes: batchBytes, baseURL: base,
                                             deadline: Date().addingTimeInterval(300), control: control,
                                             onStatus: onStatus, completion: completion)
                    case .busy:
                        // 对方同时在收的文件太多：等它传完一个文件腾出槽位再重试。
                        // 本批只建了 4 个会话（远小于对方上限 8），
                        // 所以等的一定是对方其它传输释放出来的槽位，不会自己把自己堵死。
                        guard Date() < busyDeadline else {
                            completion(.failure(NSError(domain: "MoonDrop", code: 429, userInfo: [
                                NSLocalizedDescriptionKey: "对方正在接收其它文件，请稍后重试"
                            ])))
                            return
                        }
                        DispatchQueue.global().asyncAfter(deadline: .now() + TransferEngine.busyRetryInterval) {
                            if control.isCancelled {
                                completion(.failure(TransferEngine.cancelledError()))
                            } else {
                                attempt(index, round: round)
                            }
                        }
                    }
                case .failure(let error):
                    if control.isCancelled {
                        completion(.failure(TransferEngine.cancelledError()))
                        return
                    }
                    // 服务端已明确给出协议应答（403 拒绝 / 410 取消 / 400 参数错等）：
                    // 换地址、等 90 秒都不会改变结果，立即失败且保留原始错误码与文案
                    guard TransferEngine.isRetryableConnectError(error) else {
                        completion(.failure(TransferEngine.makeError(error)))
                        return
                    }
                    NSLog("%@", "[MoonDrop] 连接失败 \(base): \(error)")
                    if firstError.value == nil { firstError.set(error) }
                    lastError.set(error)
                    attempt(index + 1, round: round)
                }
            }
        }
        attempt(0, round: 0)
    }

    private func awaitAcceptance(transferID: String, fileName: String, relPath: String,
                                 total: Int64, rootName: String?, batchID: String, fileCount: Int,
                                 batchBytes: Int64, baseURL: String, deadline: Date,
                                 control: SendControl,
                                 onStatus: @escaping (String) -> Void = { _ in },
                                 completion: @escaping (Result<String, Error>) -> Void) {
        guard !control.isCancelled else {
            completion(.failure(TransferEngine.cancelledError()))
            return
        }
        guard Date() < deadline else {
            completion(.failure(NSError(domain: "MoonDrop", code: 408, userInfo: [
                NSLocalizedDescriptionKey: "等待对方确认接收超时"
            ])))
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            guard !control.isCancelled else {
                completion(.failure(TransferEngine.cancelledError()))
                return
            }
            self.announceOnce(transferID: transferID, fileName: fileName, relPath: relPath,
                              total: total, rootName: rootName, batchID: batchID, fileCount: fileCount,
                              batchBytes: batchBytes, baseURL: baseURL, control: control) { result in
                if control.isCancelled {
                    completion(.failure(TransferEngine.cancelledError()))
                    return
                }
                switch result {
                case .success(let state):
                    switch state {
                    case .accepted:
                        completion(.success(baseURL))
                    case .pending, .busy:
                        // 还在等确认（或者对方正忙），继续轮询
                        self.awaitAcceptance(transferID: transferID, fileName: fileName, relPath: relPath,
                                             total: total, rootName: rootName, batchID: batchID,
                                             fileCount: fileCount, batchBytes: batchBytes, baseURL: baseURL,
                                             deadline: deadline, control: control, onStatus: onStatus,
                                             completion: completion)
                    }
                case .failure(let error):
                    // 等确认期间手机又被系统冻住导致一次轮询超时：在确认窗口内继续等，不直接判死
                    if TransferEngine.isRetryableConnectError(error), Date() < deadline {
                        onStatus("对端连接暂时中断，继续等待确认…")
                        DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) {
                            self.awaitAcceptance(transferID: transferID, fileName: fileName,
                                                 relPath: relPath, total: total, rootName: rootName,
                                                 batchID: batchID, fileCount: fileCount,
                                                 batchBytes: batchBytes, baseURL: baseURL,
                                                 deadline: deadline, control: control,
                                                 onStatus: onStatus, completion: completion)
                        }
                    } else {
                        completion(.failure(TransferEngine.makeError(error)))
                    }
                }
            }
        }
    }

    /// 网络/连接层失败（超时、拒绝连接、IPv6 无路由的 -1009、网络中断、DNS、代理误劫持的 502/5xx）可换地址或等待重试；
    /// 只有本地网络权限明确被拒、403/410（MoonDrop）和 400/507（MoonDropHTTP）属于明确终止条件，立即失败。
    static func isRetryableConnectError(_ error: Error) -> Bool {
        // 本地网络权限被拒必须第一时间提示去开权限（path 里含 "Local network prohibited"），不拖进 90s 重试；
        // 注意 IPv6 无路由也报 -1009 但 path 是 "No network route"，不属于权限被拒，应继续试 IPv4 或重试。
        if isLocalNetworkBlocked(error) { return false }
        let ns = error as NSError
        if ns.domain == "MoonDrop" || ns.domain == "MoonDropHTTP" { return false }
        if ns.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: ns.code) {
            case .timedOut, .cannotConnectToHost, .networkConnectionLost,
                 .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .badServerResponse:
                return true
            default:
                return false
            }
        }
        if ns.domain == NSPOSIXErrorDomain {
            return ns.code == Int(ECONNREFUSED) || ns.code == Int(ETIMEDOUT) ||
                   ns.code == Int(ENETUNREACH) || ns.code == Int(EHOSTUNREACH)
        }
        return false
    }

    /// macOS 拒绝本地网络访问时，系统会把连接直接掐掉，
    /// URLSession 报 -1009（看着像「断网」）。不认出来就会把原因说成「对方离线」，
    /// 用户只会反复开关对端 App，方向完全错了。
    static func isLocalNetworkBlocked(_ error: Error?) -> Bool {
        guard let error else { return false }
        let ns = error as NSError
        if let path = ns.userInfo["NSURLErrorNWPathKey"] as? String,
           path.contains("Local network prohibited") {
            return true
        }
        if let underlying = ns.userInfo["NSUnderlyingError"] as? NSError,
           let path = underlying.userInfo["NSURLErrorNWPathKey"] as? String,
           path.contains("Local network prohibited") {
            return true
        }
        return false
    }

    static func cancelledError() -> NSError {
        NSError(domain: "MoonDrop", code: NSUserCancelledError, userInfo: [
            NSLocalizedDescriptionKey: "已取消发送"
        ])
    }

    static func receiverCancelledError(_ message: String) -> NSError {
        NSError(domain: "MoonDrop", code: 410, userInfo: [
            NSLocalizedDescriptionKey: message
        ])
    }

    /// 把底层错误包装成带原因说明的错误；本地网络被拒时用专门的错误码，
    /// 界面上据此弹「打开系统设置」，而不是显示一句误导人的话。
    private static func makeError(_ raw: Error, waitedForWake: Bool = false) -> Error {
        if isLocalNetworkBlocked(raw) {
            return NSError(domain: "MoonDrop", code: 1009, userInfo: [
                NSLocalizedDescriptionKey: "系统未允许 MoonDrop 访问本地网络，请在「系统设置 → 隐私与安全性 → 本地网络」里打开 MoonDrop"
            ])
        }
        let ns = raw as NSError
        // 服务端明确返回的错误（如 403 对方拒绝）或非唤醒等待场景的直接失败：保留原始描述，不统一写成「等 90 秒」
        if ns.domain == "MoonDrop" || !waitedForWake {
            return raw
        }
        let reason = raw.localizedDescription
        return NSError(domain: "MoonDrop", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "\(reason)（等待 90 秒后对方仍无响应：可能已离线，或后台被系统冻结；可检查手机端后台保活设置）",
            NSUnderlyingErrorKey: raw
        ])
    }

    /// IPv6 字面量拼进 URL 必须加方括号，否则 URL 非法（-1000）
    private static func formatHost(_ host: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }

    private func announceOnce(transferID: String, fileName: String, relPath: String,
                              total: Int64, rootName: String?, batchID: String, fileCount: Int,
                              batchBytes: Int64, baseURL: String, control: SendControl,
                              completion: @escaping (Result<BeginState, Error>) -> Void) {
        var comps = URLComponents()
        comps.queryItems = [
            .init(name: "name", value: fileName),
            .init(name: "path", value: relPath),
            .init(name: "size", value: String(total)),
            .init(name: "root", value: rootName ?? ""),
            .init(name: "batch", value: batchID),
            .init(name: "from", value: Config.shared.deviceName),
            // 设备 ID 让接收端能记住「这台 Mac 已被信任」，被信任后不再逐次确认
            .init(name: "fromid", value: Config.shared.deviceID),
            .init(name: "files", value: String(fileCount)),
            .init(name: "bytes", value: String(batchBytes))
        ]
        guard let url = URL(string: "\(baseURL)/macdrop/begin?id=\(transferID)&\(comps.percentEncodedQuery ?? "")") else {
            completion(.failure(URLError(.badURL))); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 4
        var taskRef: URLSessionDataTask?
        let task = LANHttp.session.dataTask(with: req) { data, resp, err in
            if let t = taskRef { control.unregister(t) }
            if control.isCancelled { return completion(.failure(TransferEngine.cancelledError())) }
            if let err { return completion(.failure(err)) }
            guard let code = (resp as? HTTPURLResponse)?.statusCode else {
                return completion(.failure(URLError(.badServerResponse)))
            }
            if code == 200 { return completion(.success(.accepted)) }
            if code == 202 { return completion(.success(.pending)) }
            if code == 429 {
                // 对方同时在收的文件太多：等它传完一个文件腾出槽位
                return completion(.success(.busy))
            }
            if code == 403 {
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "对方已拒绝接收"
                return completion(.failure(NSError(domain: "MoonDrop", code: 403, userInfo: [
                    NSLocalizedDescriptionKey: text
                ])))
            }
            if code == 410 {
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "接收方已取消接收"
                return completion(.failure(TransferEngine.receiverCancelledError(text)))
            }
            // 400 参数错误 / 507 空间不足属于明确业务失败，立即报错并保留服务端原因；
            // 其余非成功码（含代理误劫持返回的 502、服务短暂 5xx）按可重试异常处理，在唤醒窗口内继续尝试。
            let rawText = data.flatMap { String(data: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = (!rawText.isEmpty && rawText.count <= 120 && !rawText.contains("<")) ? rawText : ""
            if code == 400 || code == 507 {
                return completion(.failure(NSError(domain: "MoonDropHTTP", code: code, userInfo: [
                    NSLocalizedDescriptionKey: detail.isEmpty ? "对方拒绝了请求（HTTP \(code)）" : detail
                ])))
            }
            completion(.failure(NSError(domain: NSURLErrorDomain, code: URLError.badServerResponse.rawValue, userInfo: [
                NSLocalizedDescriptionKey: detail.isEmpty ? "对端或网络返回异常（HTTP \(code)）" : detail
            ])))
        }
        taskRef = task
        guard control.register(task) else {
            completion(.failure(TransferEngine.cancelledError()))
            return
        }
        task.resume()
    }

    /// 读取文件的某一段（每个并发任务各开一个句柄，按偏移定位）
    private static func readChunk(at url: URL, offset: Int64, length: Int64) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: Int(length)), !data.isEmpty else {
            throw NSError(domain: "MoonDrop", code: 500,
                          userInfo: [NSLocalizedDescriptionKey: "读取文件时提前结束"])
        }
        return data
    }

    /// 发送一个分块并等待结果（工作线程里同步调用）。
    /// 分块在接收端按偏移幂等去重，网络抖动/短暂断连时最多重试 3 次（与 Android 端一致）；
    /// finish 非幂等，不在此处重试。
    private static func postChunk(baseURL: String, transferID: String,
                                  offset: Int64, data: Data,
                                  control: SendControl) throws {
        var lastError: Error?
        for attempt in 0..<3 {
            if control.isCancelled { throw cancelledError() }
            do {
                try postChunkOnce(baseURL: baseURL, transferID: transferID,
                                  offset: offset, data: data, control: control)
                return
            } catch {
                if control.isCancelled { throw cancelledError() }
                let ns = error as NSError
                if (ns.domain == "MoonDrop" && ns.code == 410) || !isRetryableConnectError(error) {
                    throw error
                }
                lastError = error
                if attempt < 2 {
                    // 400ms / 800ms 退避，睡眠切片以便用户取消时立刻响应
                    var remaining = 0.4 * Double(attempt + 1)
                    while remaining > 0 {
                        if control.isCancelled { throw cancelledError() }
                        let step = min(0.1, remaining)
                        Thread.sleep(forTimeInterval: step)
                        remaining -= step
                    }
                }
            }
        }
        throw lastError ?? URLError(.networkConnectionLost)
    }

    private static func postChunkOnce(baseURL: String, transferID: String,
                                      offset: Int64, data: Data,
                                      control: SendControl) throws {
        if control.isCancelled { throw cancelledError() }
        guard let url = URL(string: "\(baseURL)/macdrop/chunk?id=\(transferID)&offset=\(offset)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(String(data.count), forHTTPHeaderField: "Content-Length")

        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Void, Error> = .success(())
        var taskRef: URLSessionUploadTask?
        let task = LANHttp.session.uploadTask(with: request, from: data) { _, response, error in
            if let t = taskRef { control.unregister(t) }
            if control.isCancelled {
                result = .failure(cancelledError())
            } else if let error {
                result = .failure(error)
            } else if let code = (response as? HTTPURLResponse)?.statusCode {
                if code == 410 {
                    result = .failure(receiverCancelledError("接收方已取消接收"))
                } else if !(200..<300).contains(code) {
                    result = .failure(URLError(.badServerResponse))
                }
            }
            semaphore.signal()
        }
        taskRef = task
        guard control.register(task) else { throw cancelledError() }
        task.resume()
        semaphore.wait()
        if control.isCancelled { throw cancelledError() }
        try result.get()
    }

    /// 收尾：校验并交付
    private static func postFinish(baseURL: String, transferID: String,
                                   control: SendControl) throws {
        if control.isCancelled { throw cancelledError() }
        guard let url = URL(string: "\(baseURL)/macdrop/finish?id=\(transferID)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30

        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Void, Error> = .success(())
        var taskRef: URLSessionDataTask?
        let task = LANHttp.session.dataTask(with: request) { _, response, error in
            if let t = taskRef { control.unregister(t) }
            if control.isCancelled {
                result = .failure(cancelledError())
            } else if let error {
                result = .failure(error)
            } else if let code = (response as? HTTPURLResponse)?.statusCode {
                if code == 410 {
                    result = .failure(receiverCancelledError("接收方已取消接收"))
                } else if !(200..<300).contains(code) {
                    result = .failure(URLError(.badServerResponse))
                }
            }
            semaphore.signal()
        }
        taskRef = task
        guard control.register(task) else { throw cancelledError() }
        task.resume()
        semaphore.wait()
        if control.isCancelled { throw cancelledError() }
        try result.get()
    }

    /// 放弃一个未完成的传输
    private static func abort(transferID: String, baseURL: String) {
        guard let url = URL(string: "\(baseURL)/macdrop/abort?id=\(transferID)") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        LANHttp.session.dataTask(with: request).resume()
    }

    // MARK: - 辅助

    /// 把拖进来的 URL 展开成文件列表，目录递归
    func expand(urls: [URL]) -> [FileItem] {
        var out: [FileItem] = []

        func walk(_ url: URL, prefix: String) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
            let name = url.lastPathComponent
            // 隐藏文件（.DS_Store 等）不参与传输，和移动端保持一致
            guard !name.hasPrefix(".") else { return }
            if isDir.boolValue {
                guard let kids = try? fm.contentsOfDirectory(at: url,
                                                            includingPropertiesForKeys: [.isDirectoryKey],
                                                            options: [.skipsHiddenFiles]) else { return }
                for kid in kids.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    walk(kid, prefix: prefix.isEmpty ? kid.lastPathComponent
                                                     : "\(prefix)/\(kid.lastPathComponent)")
                }
            } else {
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                out.append(FileItem(url: url, relativePath: prefix, size: size))
            }
        }

        for u in urls {
            walk(u, prefix: u.lastPathComponent)
        }
        return out
    }

    private func stagingDir() -> URL {
        Config.stagingDir
    }

    private func sanitize(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 把 path 的目录部分拆成安全的目录名；path 只有文件名时用 root 兜底。
    private func relativeDirectories(path: String?, root: String?) -> [String] {
        let directories = ((path ?? "") as NSString).deletingLastPathComponent
        var components = directories.split(separator: "/")
            .map { sanitize(String($0)) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        if components.isEmpty, let root, !root.isEmpty {
            components = [sanitize(root)]
        }
        return components
    }

    /// 同名避让：foo.txt -> foo (1).txt
    private func uniqueURL(in dir: URL, name: String) -> URL {
        var candidate = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var i = 1
        while true {
            let n = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            candidate = dir.appendingPathComponent(n)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            i += 1
            if i > 999 { return dir.appendingPathComponent("\(stem)-\(UUID().uuidString).\(ext)") }
        }
    }
}