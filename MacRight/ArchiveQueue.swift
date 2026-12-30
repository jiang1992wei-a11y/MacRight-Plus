import AppKit
import Combine
import UserNotifications

enum ArchivePhase {
    case waiting, running, paused, cancelling, password, cancelled, failed, finished

    var terminal: Bool { self == .finished || self == .cancelled || self == .failed }
}

// 界面只接收可显示的状态。密码和沙盒授权不进入任务列表、通知或配置。
struct ArchiveTask: Identifiable {
    let id: UUID
    let title: String
    let detail: String
    let extracting: Bool
    var encrypted: Bool
    var batchCount: Int
    var testing = false
    var converting = false
    var imageCreation = false
    var showProgressPanel = false
    var sourceUnlock = false
    var phase: ArchivePhase = .waiting
    var progress: Double = -1
    var copyFraction: Double?
    var stats = ""
    var spaceWarning = ""
    var results: [URL] = []
    var error = ""
    let created = Date()
    // 同一行可以重试多次。确认框只能操作当时可见的那次任务。
    var attempt = UUID()
    var retried = false
    var canPause: Bool { phase == .waiting || (phase == .running && !imageCreation) }
    var canCancel: Bool { !phase.terminal && phase != .cancelling }
    var canSharePassword: Bool { batchCount > 1 && !retried }
    var displayedProgress: Double { copyFraction ?? progress }
}

// 按每次尝试跟踪浮窗，避免历史记录重现。手动关闭只隐藏进度，
// 后续的密码请求、失败和新的重试仍然可见。
struct ArchivePanelSession {
    private var hidden: [UUID: ArchivePhase] = [:]
    private var active = Set<UUID>()

    mutating func rows(_ tasks: [ArchiveTask]) -> [ArchiveTask] {
        let candidates = tasks.filter(\.showProgressPanel)
        let current = Set(candidates.map(\.attempt))
        hidden = hidden.filter { current.contains($0.key) }
        let visible = candidates.filter { task in
            guard let prior = hidden[task.attempt] else { return true }
            return (task.phase == .failed || task.phase == .password) && prior != task.phase
        }
        let pending = visible.filter { !$0.phase.terminal || $0.phase == .failed }
        if pending.isEmpty {
            // 最后一批刚结束的记录短暂显示完成状态，再自动收起。
            return visible.filter { active.contains($0.attempt) }
        }
        active = Set(pending.map(\.attempt))
        for id in active { hidden[id] = nil }
        return pending
    }

    mutating func dismiss(_ tasks: [ArchiveTask]) {
        for task in tasks { hidden[task.attempt] = task.phase }
        active.removeAll()
    }
}

// 菜单栏只接收不含路径和口令的轻量状态。单任务显示实际百分比，多任务显示数量。
struct ArchiveMenuState: Equatable {
    var symbol = "cursorarrow.click"
    var text = ""
    var description = "没有进行中的任务"

    init(_ tasks: [ArchiveTask] = []) {
        let active = tasks.filter { !$0.phase.terminal }
        guard !active.isEmpty else {
            if tasks.contains(where: { $0.phase == .failed }) {
                symbol = "exclamationmark.triangle"
                description = "有失败的任务"
            }
            return
        }
        let running = active.filter { $0.phase == .running }
        if let task = running.first, active.count == 1, task.displayedProgress >= 0 {
            let copying = task.copyFraction != nil
            symbol = copying ? "doc.on.doc" : "archivebox"
            text = task.displayedProgress.formatted(.percent.precision(.fractionLength(0)))
            description = (copying ? "复制进度 " : "任务进度 ") + text
        } else {
            if active.contains(where: { $0.phase == .password }) { symbol = "lock.fill" }
            else if running.isEmpty && active.contains(where: { $0.phase == .paused }) { symbol = "pause.circle" }
            else { symbol = "arrow.triangle.2.circlepath" }
            text = String(active.count)
            description = "\(active.count) 项未完成，\(running.count) 项正在处理"
        }
    }
}

// 跨盘复制单独计量，不将预检时间、暂停时间或同卷克隆的字节计入吞吐率。
struct ArchiveCopyMeter {
    private var start: (Int64, TimeInterval)?

    mutating func update(_ bytes: Int64, total: Int64, activeTime: TimeInterval) -> (fraction: Double?, text: String) {
        if start == nil { start = (bytes, activeTime) }
        guard total > 0, bytes < total else { return (nil, "复制完成，正在检查压缩包…") }
        let done = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        var text = "正在复制源文件 · \(done) / \(size)"
        if let (initial, time) = start, activeTime - time >= 0.25, bytes > initial {
            let rate = Double(bytes - initial) / (activeTime - time)
            if rate.isFinite && rate < Double(Int64.max) {
                text += " · 约 " + ByteCountFormatter.string(fromByteCount: Int64(rate), countStyle: .file) + "/秒"
            }
        }
        return (Double(bytes) / Double(total), text)
    }
}

// 一次访达选择可产生多个任务，最后一个使用者释放时再结束目录访问。
final class ArchiveDirectoryAccess: Sendable {
    let url: URL
    private let scoped: Bool
    private let identity: (dev_t, ino_t)?

    private static func identity(_ url: URL) -> (dev_t, ino_t)? {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return (info.st_dev, info.st_ino)
    }

    init(_ url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
        identity = Self.identity(url)
    }

    func matches(_ folder: URL) -> Bool {
        guard folder.standardizedFileURL.path == url.standardizedFileURL.path,
              let identity, let current = Self.identity(folder) else { return false }
        return identity == current
    }
    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
}

@MainActor
final class ArchiveQueue: ObservableObject {
    nonisolated static let historyLimit = 100
    nonisolated static let upgradeMessage = "正在等待任务完成后升级，请先在任务中心取消升级。"

    // 历史可由用户随时清空。批次独立持有计数和按提交顺序排列的结果，直到最后一个任务结束。
    private final class Batch {
        let id = UUID()
        var remaining: Int
        var results: [[URL]]
        var successes = 0
        var failures = 0
        var cancellations = 0

        init(count: Int) {
            remaining = count
            results = Array(repeating: [], count: count)
        }
    }

    private final class Work {
        let batch: Batch
        let position: Int
        var job: ArchiveJob
        let access: ArchiveDirectoryAccess?
        let outputAccess: ArchiveDirectoryAccess?
        let snapshots = ArchiveSnapshotCache()
        var engine: ArchiveEngine?
        var imageEngine: DiskImageEngine?
        var imageClient: DiskImageClient?
        var start = Date()
        var elapsed: TimeInterval = 0
        var size: Int64 = 0
        var copyMeter = ArchiveCopyMeter()
        var attemptedPassword = false
        var retryPassword: String?
        var held = false

        init(_ job: ArchiveJob, batch: Batch, position: Int, access: ArchiveDirectoryAccess?,
             outputAccess: ArchiveDirectoryAccess? = nil) {
            self.job = job
            self.batch = batch
            self.position = position
            self.access = access
            self.outputAccess = outputAccess
        }

        func clearSecrets() {
            job.password = nil
            job.sourcePassword = nil
            retryPassword = nil
        }

        func cancel() {
            clearSecrets()
            if engine == nil { snapshots.clear() }
            imageClient?.cancel()
            imageEngine?.cancel()
            engine?.cancel()
        }
    }

    @Published private(set) var tasks: [ArchiveTask] = []
    @Published private(set) var limit = 2
    @Published private(set) var activeCount = 0
    @Published private(set) var upgrading = false
    // 只有显式请求才打开完整任务中心。后台任务的进度、密码和错误由独立面板处理。
    let taskCenterRequests = PassthroughSubject<Void, Never>()
    private var work: [UUID: Work] = [:]
    private var retries: [UUID: ArchiveJob] = [:]
    private var completedOrder: [UUID] = []
    private var fifo: [UUID] = []
    private let worker = DispatchQueue(label: "com.macright.archive", qos: .userInitiated, attributes: .concurrent)
    private let executable: URL?
    private let showFiles: ([URL]) -> Void
    private let grants: ArchiveFolderGrants
    private var selectResults = true
    private var notify = false
    private var onStop: (() -> Void)?

    init(executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "7zz"),
         grants: ArchiveFolderGrants? = nil,
         showFiles: @escaping ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }) {
        self.executable = executable
        self.grants = grants ?? .shared
        self.showFiles = showFiles
    }

    func configure(_ prefs: ArchivePreferences) {
        limit = min(3, max(1, prefs.limit))
        selectResults = prefs.selectResults
        notify = prefs.notify
        schedule()
    }

    func setUpgrading(_ value: Bool) { upgrading = value }

    func enqueue(_ jobs: [ArchiveJob], access: ArchiveDirectoryAccess? = nil) throws {
        try enqueueBatch(jobs.map { ($0, access) })
    }

    func enqueueBatch(_ submissions: [(ArchiveJob, ArchiveDirectoryAccess?)], showProgressPanel: Bool = false) throws {
        guard !upgrading else { throw SettingsError(Self.upgradeMessage) }
        guard !submissions.isEmpty, onStop == nil else { throw SettingsError("没有可提交的任务。") }
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw SettingsError("压缩引擎缺失，请重新安装 MacRight+。")
        }
        let batch = Batch(count: submissions.count)
        let added = submissions.enumerated().map { position, submission -> ArchiveTask in
            let (job, access) = submission
            let id = UUID()
            let input = job.inputs.count == 1 ? job.inputs[0].lastPathComponent : "\(job.inputs.count) 个项目"
            let suffix = job.image?.format.lowercased() ?? job.format.suffix
            let title = job.extracting || job.testing ? input : job.name + "." + suffix
            let method: String
            if let image = job.image { method = "创建 " + image.format }
            else if job.testing { method = "完整性测试" }
            else if job.converting { method = input + " → " + job.format.rawValue }
            else if job.selectedPaths != nil { method = "选择性提取" }
            else { method = job.extracting ? (job.here ? "当前位置" : "同名文件夹") : job.format.rawValue }
            let volume = job.splitMB.map { " · 每卷 \($0) MiB" } ?? ""
            let detail = method + volume + " · " + job.destination.path
            work[id] = Work(job, batch: batch, position: position, access: access)
            fifo.append(id)
            return ArchiveTask(id: id, title: title, detail: detail, extracting: job.extracting,
                               encrypted: !job.extracting && job.password != nil, batchCount: submissions.count,
                               testing: job.testing, converting: job.converting, imageCreation: job.image != nil,
                               showProgressPanel: showProgressPanel)
        }
        tasks.insert(contentsOf: added, at: 0)
        schedule()
    }

    private func index(_ id: UUID) -> Int? { tasks.firstIndex { $0.id == id } }

    // 暂停的子进程仍占内存，保留执行位。等待密码则释放执行位，避免卡住整个批次。
    private func schedule() {
        let count = tasks.lazy.filter { !$0.phase.terminal }.count
        if activeCount != count { activeCount = count }
        if let done = onStop {
            if work.values.allSatisfy({ $0.engine == nil }) {
                onStop = nil
                DispatchQueue.main.async { done() }
            }
            return
        }
        guard let executable else { return }
        var free = limit - work.values.filter({ $0.engine != nil }).count
        while free > 0, let next = fifo.firstIndex(where: { work[$0]?.held != true }) {
            let id = fifo.remove(at: next)
            guard let i = index(id), tasks[i].phase == .waiting, let item = work[id] else { continue }
            free -= 1
            let engine = ArchiveEngine(executable: executable, snapshots: item.snapshots)
            engine.onSpaceWarning = { [weak self, weak engine] warning in
                DispatchQueue.main.async { [weak self, weak engine] in
                    guard let self, let engine, self.work[id]?.engine === engine, let i = self.index(id),
                          [.running, .paused].contains(self.tasks[i].phase) else { return }
                    self.tasks[i].spaceWarning = warning
                }
            }
            let job = item.job
            item.engine = engine
            item.start = Date()
            item.elapsed = 0
            item.size = 0
            item.copyMeter = ArchiveCopyMeter()
            item.attemptedPassword = job.converting ? job.sourcePassword != nil : job.password != nil
            item.clearSecrets()
            // 转换时旧包口令与新包密码必须分开。等待旧包口令时仅为本任务保留目标密码。
            if job.converting { item.job.password = job.password }
            let disk = job.image != nil ? DiskImageEngine() : nil
            disk?.onSpaceWarning = engine.onSpaceWarning
            let client = job.image != nil || job.mountedRoot != nil ? DiskImageClient() : nil
            item.imageEngine = disk
            item.imageClient = client
            tasks[i].phase = .running
            tasks[i].stats = job.extracting ? "正在检查压缩包…" : "正在检查所选项目…"
            worker.async { [weak self] in
                let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .suddenTerminationDisabled],
                                                                     reason: "MacRight+ 压缩与解压")
                defer { ProcessInfo.processInfo.endActivity(activity) }
                let progress: (Double) -> Void = { [weak self] value in
                    DispatchQueue.main.async { [weak self] in self?.update(id, progress: value) }
                }
                let onTotalBytes: (Int64) -> Void = { [weak self] bytes in
                    DispatchQueue.main.async { [weak self] in self?.work[id]?.size = bytes }
                }
                let result = Result { () throws -> [URL] in
                    if let image = job.image, let disk, let client {
                        disk.expand = { url, _ in
                            _ = try client.run(ImageRequest(action: .expandNewImage, source: url))
                        }
                        let result = try disk.create(inputs: job.inputs, destination: job.destination,
                                                     name: job.name, format: image.format, mode: image.mode,
                                                     password: job.password, onTotalBytes: onTotalBytes, progress: progress)
                        return [result]
                    }
                    if let root = job.mountedRoot, let client, let image = job.inputs.first {
                        guard try client.contains(image, mount: root) else {
                            throw ArchiveFailure.message("挂载状态已变化，请重新浏览磁盘映像。")
                        }
                        return try engine.extractMounted(job, onTotalBytes: onTotalBytes, progress: progress)
                    }
                    return try engine.run(job, onTotalBytes: onTotalBytes, onCopyProgress: { copied, total in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, let item = self.work[id], item.engine === engine, let i = self.index(id),
                                  self.tasks[i].phase == .running else { return }
                            let elapsed = item.elapsed + Date().timeIntervalSince(item.start)
                            let current = item.copyMeter.update(copied, total: total, activeTime: elapsed)
                            self.tasks[i].copyFraction = current.fraction
                            self.tasks[i].stats = current.text
                        }
                    }, progress: progress)
                }
                DispatchQueue.main.async { [weak self] in self?.complete(id, result) }
            }
        }
    }

    private func update(_ id: UUID, progress: Double) {
        guard let i = index(id), let item = work[id], tasks[i].phase == .running else { return }
        let fraction = min(1, max(tasks[i].progress, progress))
        if tasks[i].copyFraction != nil { tasks[i].copyFraction = nil }
        tasks[i].progress = fraction
        guard item.size > 0 else { return }
        let elapsed = item.elapsed + Date().timeIntervalSince(item.start)
        let bytes = Double(item.size)
        var stats = ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)
        if fraction > 0.001, elapsed >= 0.5, fraction < 1 {
            let rate = ByteCountFormatter.string(fromByteCount: Int64(bytes * fraction / elapsed), countStyle: .file)
            let remaining = Int(ceil(elapsed * (1 - fraction) / fraction))
            let eta = remaining > 90 ? "\(remaining / 60) 分钟" : "\(remaining) 秒"
            stats += " · 约 \(rate)/秒 · 预计剩余 \(eta)"
        }
        tasks[i].stats = stats
    }

    private func complete(_ id: UUID, _ result: Result<[URL], Error>) {
        guard let i = index(id), let item = work[id] else { return }
        item.engine = nil
        item.imageEngine = nil
        item.imageClient = nil
        tasks[i].copyFraction = nil
        tasks[i].stats = ""
        tasks[i].spaceWarning = ""
        switch result {
        case .success(let urls):
            tasks[i].results = urls.map { URL(fileURLWithPath: $0.path, isDirectory: $0.hasDirectoryPath) }
            tasks[i].phase = .finished
            tasks[i].progress = 1
            tasks[i].stats = item.job.testing ? "完整性测试通过" : "\(urls.count) 个项目"
        case .failure(ArchiveFailure.password) where (item.job.extracting || item.job.converting || item.job.testing) && tasks[i].phase != .cancelling:
            if !item.job.converting { tasks[i].encrypted = true }
            tasks[i].sourceUnlock = item.job.converting
            if let candidate = item.retryPassword {
                item.job.password = candidate
                item.retryPassword = nil
                requeue(i)
                return
            }
            tasks[i].phase = .password
            tasks[i].error = item.attemptedPassword ? "密码不正确或文件损坏，请重试。" : ""
            schedule()
            return
        case .failure(ArchiveFailure.cancelled):
            tasks[i].phase = .cancelled
        case .failure(let failure):
            if tasks[i].phase == .cancelling {
                tasks[i].phase = .cancelled
            } else {
                tasks[i].phase = .failed
                tasks[i].error = failure.localizedDescription
            }
        }
        finish(i)
        trimHistory()
        schedule()
    }

    // 终态释放授权、密码和待重试快照。失败或取消只缓存普通路径和原选项。
    private func finish(_ i: Int) {
        let task = tasks[i]
        guard task.phase.terminal, let item = work.removeValue(forKey: task.id) else { return }
        item.clearSecrets()
        item.snapshots.clear()
        completedOrder.append(task.id)
        let batch = item.batch
        if task.phase == .finished {
            batch.successes += 1
            batch.results[item.position] = task.results
        } else {
            if task.phase == .failed { batch.failures += 1 } else { batch.cancellations += 1 }
            if onStop == nil { retries[task.id] = item.job.retryPlan }
        }
        batch.remaining -= 1
        guard batch.remaining == 0, onStop == nil else { return }
        let results = batch.results.flatMap { $0 }
        if selectResults && !results.isEmpty { showFiles(results) }
        if notify && batch.successes + batch.failures > 0 {
            let message = UNMutableNotificationContent()
            message.title = "MacRight+ · 压缩与解压"
            message.body = "任务结束，成功 \(batch.successes) 项，失败 \(batch.failures) 项，取消 \(batch.cancellations) 项。"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: batch.id.uuidString,
                                                                           content: message, trigger: nil))
        }
    }

    func pause(_ id: UUID) {
        guard !upgrading, onStop == nil, let i = index(id) else { return }
        pauseTask(i)
    }

    func pauseAll() {
        guard !upgrading, onStop == nil else { return }
        for i in tasks.indices where tasks[i].canPause { pauseTask(i) }
    }

    private func pauseTask(_ i: Int) {
        guard tasks[i].canPause, let item = work[tasks[i].id] else { return }
        if let engine = item.engine {
            item.elapsed += Date().timeIntervalSince(item.start)
            engine.pause()
            tasks[i].stats = "暂停期间仍占用一个并行名额"
        } else {
            // 保留原排队位置，不占执行位。创建映像只能在启动前暂停。
            item.held = true
            tasks[i].stats = "已暂停排队，继续后按原顺序启动"
        }
        tasks[i].phase = .paused
    }

    func resume(_ id: UUID) {
        guard let i = index(id), tasks[i].phase == .paused else { return }
        resumeTask(i)
        schedule()
    }

    func resumeAll() {
        for i in tasks.indices where tasks[i].phase == .paused { resumeTask(i) }
        schedule()
    }

    private func resumeTask(_ i: Int) {
        guard let item = work[tasks[i].id] else { return }
        if item.held {
            item.held = false
            tasks[i].phase = .waiting
            tasks[i].stats = ""
            return
        }
        item.start = Date()
        tasks[i].phase = .running
        tasks[i].stats = "正在继续…"
        item.engine?.resume()
    }

    func cancel(_ id: UUID) {
        guard let i = index(id), tasks[i].canCancel else { return }
        cancelAll(attempts: [tasks[i].attempt])
    }

    func cancelAll(then done: @escaping () -> Void) {
        onStop = done
        cancelAll()
    }

    // 普通取消不触发退出，不阻止后续提交。先一次性移出等待项，再统一调度。
    func cancelAll(attempts: Set<UUID>? = nil) {
        var removed = Set<UUID>()
        for i in tasks.indices where tasks[i].canCancel {
            let task = tasks[i]
            guard attempts?.contains(task.attempt) != false, let item = work[task.id] else { continue }
            item.cancel()
            if item.engine != nil {
                tasks[i].phase = .cancelling
            } else {
                removed.insert(task.id)
                tasks[i].phase = .cancelled
                tasks[i].error = ""
                tasks[i].stats = ""
                finish(i)
            }
        }
        fifo.removeAll { removed.contains($0) }
        trimHistory()
        schedule()
    }

    private func requeue(_ i: Int) {
        tasks[i].phase = .waiting
        tasks[i].progress = -1
        tasks[i].stats = ""
        tasks[i].error = ""
        fifo.append(tasks[i].id)
        schedule()
    }

    func retry(_ id: UUID) {
        guard let i = index(id), [.failed, .cancelled].contains(tasks[i].phase) else { return }
        _ = retryTasks([i])
    }

    @discardableResult
    func retryFailed(attempts: Set<UUID>? = nil) -> Int {
        let indices = tasks.indices.filter { tasks[$0].phase == .failed && attempts?.contains(tasks[$0].attempt) != false }
        return retryTasks(indices)
    }

    private func retryTasks(_ indices: [Int]) -> Int {
        guard !upgrading, onStop == nil, !indices.isEmpty else { return 0 }
        let fm = FileManager.default
        var leases = [String: ArchiveDirectoryAccess]()
        func permission(_ folder: URL) -> ArchiveDirectoryAccess? {
            let path = folder.standardizedFileURL.path
            if let access = leases[path] { return access }
            if let access = grants.resolve(folder) { leases[path] = access; return access }
            return nil
        }
        // 只重新取得精确匹配的已授权目录。权限丢失的项目仍留在原行，不为整批弹出授权框。
        var ready = [(Int, ArchiveJob, ArchiveDirectoryAccess?, ArchiveDirectoryAccess?)]()
        for i in indices {
            guard let job = retries[tasks[i].id], let first = job.inputs.first else { continue }
            let source = first.deletingLastPathComponent()
            let access = permission(source)
            let output = job.testing ? nil : permission(job.destination)
            let needsVolumes = (job.extracting || job.testing || job.converting) && first.pathExtension == "001"
            guard job.inputs.allSatisfy({ fm.isReadableFile(atPath: $0.path) }),
                  !needsVolumes || fm.isReadableFile(atPath: source.path),
                  job.mountedRoot.map({ fm.isReadableFile(atPath: $0.path) }) != false,
                  job.testing || fm.isWritableFile(atPath: job.destination.path) else {
                tasks[i].error = "无法访问原文件或保存目录，请重新选择文件和目录。"
                continue
            }
            ready.append((i, job, access, output))
        }
        guard !ready.isEmpty else { return 0 }
        let batch = Batch(count: ready.count)
        for (position, entry) in ready.enumerated() {
            let (i, job, access, output) = entry
            let id = tasks[i].id
            retries[id] = nil
            completedOrder.removeAll { $0 == id }
            work[id] = Work(job, batch: batch, position: position, access: access, outputAccess: output)
            tasks[i].attempt = UUID()
            tasks[i].retried = true
            tasks[i].batchCount = ready.count
            tasks[i].sourceUnlock = false
            tasks[i].progress = -1
            tasks[i].stats = ""
            tasks[i].error = ""
            tasks[i].phase = tasks[i].encrypted ? .password : .waiting
            if tasks[i].phase == .waiting { fifo.append(id) }
        }
        schedule()
        return ready.count
    }

    // 口令只传递给同批次需要密码的任务。正在检测的包若无需密码，结果返回后即丢弃候选。
    func unlock(_ id: UUID, password: String, reuse: Bool) {
        guard let index = index(id), tasks[index].phase == .password, let source = work[id] else { return }
        let reading = source.job.extracting || source.job.testing || tasks[index].sourceUnlock
        let limit = reading ? ArchiveEngine.extractionPasswordLimit : ArchiveEngine.creationPasswordLimit
        guard !password.isEmpty, password.utf16.count <= limit, password.rangeOfCharacter(from: .controlCharacters) == nil,
              reading || source.job.image != nil || source.job.format != .zip || password.utf8.allSatisfy({ (32...126).contains($0) }) else {
            tasks[index].error = "密码格式不符合要求，最多 \(limit) 个 UTF-16 编码单元。创建 ZIP 请使用可打印的半角字符。"
            return
        }
        for i in tasks.indices {
            // 批量重试可能来自不同批次、格式或加解密方向，此时只允许逐项输入。
            guard let item = work[tasks[i].id], item.batch === source.batch,
                  i == index || (reuse && tasks[index].canSharePassword) else { continue }
            switch tasks[i].phase {
            case .password:
                if tasks[i].sourceUnlock { item.job.sourcePassword = password }
                else { item.job.password = password }
                requeue(i)
            case .waiting where item.job.extracting && item.job.password == nil:
                item.job.password = password
            case .running, .paused:
                if item.job.extracting && !item.attemptedPassword { item.retryPassword = password }
            default: break
            }
        }
    }

    func reveal(_ id: UUID) {
        guard let i = index(id), !tasks[i].results.isEmpty else { return }
        showFiles(tasks[i].results)
    }

    func clearCompleted() {
        trimHistory(keeping: 0)
    }

    private func trimHistory(keeping limit: Int = ArchiveQueue.historyLimit) {
        let extra = completedOrder.count - limit
        guard extra > 0 else { return }
        let expired = Set(completedOrder.prefix(extra))
        completedOrder.removeFirst(extra)
        for id in expired { retries[id] = nil }
        tasks.removeAll { expired.contains($0.id) }
    }
}

private extension ArchiveJob {
    var retryPlan: ArchiveJob {
        func path(_ url: URL) -> URL { URL(fileURLWithPath: url.path, isDirectory: url.hasDirectoryPath) }
        return ArchiveJob(inputs: inputs.map(path), destination: path(destination), format: format, level: level,
                          name: name, hideNames: hideNames, extracting: extracting, here: here, splitMB: splitMB,
                          smart: smart, clean: clean, selectedPaths: selectedPaths, converting: converting,
                          testing: testing, image: image, mountedRoot: mountedRoot.map(path))
    }
}
