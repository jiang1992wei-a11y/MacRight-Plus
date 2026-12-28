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
    var sourceUnlock = false
    var phase: ArchivePhase = .waiting
    var progress: Double = -1
    var copyFraction: Double?
    var stats = ""
    var spaceWarning = ""
    var results: [URL] = []
    var error = ""
    let created = Date()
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
final class ArchiveDirectoryAccess {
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

        init(_ job: ArchiveJob, batch: Batch, position: Int, access: ArchiveDirectoryAccess?) {
            self.job = job
            self.batch = batch
            self.position = position
            self.access = access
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

    func enqueueBatch(_ submissions: [(ArchiveJob, ArchiveDirectoryAccess?)]) throws {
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
                               testing: job.testing, converting: job.converting, imageCreation: job.image != nil)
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
        while free > 0, !fifo.isEmpty {
            let id = fifo.removeFirst()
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
        guard let i = index(id), tasks[i].phase == .running, let item = work[id], item.job.image == nil else { return }
        item.elapsed += Date().timeIntervalSince(item.start)
        item.engine?.pause()
        tasks[i].phase = .paused
        tasks[i].stats = "暂停期间仍占用一个并行名额"
    }

    func resume(_ id: UUID) {
        guard let i = index(id), tasks[i].phase == .paused, let item = work[id] else { return }
        item.start = Date()
        tasks[i].phase = .running
        tasks[i].stats = "正在继续…"
        item.engine?.resume()
    }

    func cancel(_ id: UUID) {
        guard let i = index(id), let item = work[id], !tasks[i].phase.terminal else { return }
        item.cancel()
        if item.engine != nil {
            tasks[i].phase = .cancelling
        } else {
            fifo.removeAll { $0 == id }
            tasks[i].phase = .cancelled
            tasks[i].error = ""
            finish(i)
            trimHistory()
            schedule()
        }
    }

    func cancelAll(then done: @escaping () -> Void) {
        onStop = done
        fifo.removeAll()
        let ids = tasks.filter { !$0.phase.terminal }.map(\.id)
        for id in ids {
            work[id]?.cancel()
            if let i = index(id), work[id]?.engine != nil {
                tasks[i].phase = .cancelling
            } else if let i = index(id) {
                tasks[i].phase = .cancelled
                finish(i)
            }
        }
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
        guard !upgrading, onStop == nil, let i = index(id), [.failed, .cancelled].contains(tasks[i].phase),
              let job = retries[id], let first = job.inputs.first else { return }
        let fm = FileManager.default
        let source = first.deletingLastPathComponent()
        let access = grants.resolve(source)
        guard job.inputs.allSatisfy({ fm.isReadableFile(atPath: $0.path) }),
              job.testing || fm.isWritableFile(atPath: job.destination.path) else {
            tasks[i].error = "无法访问原文件或保存目录，请重新选择文件和目录。"
            return
        }
        retries[id] = nil
        completedOrder.removeAll { $0 == id }
        work[id] = Work(job, batch: Batch(count: 1), position: 0, access: access)
        tasks[i].batchCount = 1
        tasks[i].sourceUnlock = false
        if tasks[i].encrypted {
            tasks[i].phase = .password
            tasks[i].error = ""
            schedule()
        } else { requeue(i) }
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
            guard let item = work[tasks[i].id], item.batch === source.batch, i == index || reuse else { continue }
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
