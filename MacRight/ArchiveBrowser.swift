import AppKit
import Combine

// 仅由主程序按需读取。切换选择会使旧的异步结果失效。
@MainActor
final class ArchiveBrowser: ObservableObject {
    enum Action { case list, mount, eject, verify, readVolume }
    @Published var catalog: ArchiveCatalog?
    @Published private(set) var mounts: [URL] = []
    @Published private(set) var busy = false
    private(set) var canCancel = true
    @Published private(set) var status = ""
    @Published private(set) var error = ""
    @Published private(set) var locked: Action?
    @Published private(set) var size: Int64?
    @Published private(set) var modified: Date?
    @Published private(set) var source: URL?
    @Published var password = ""
    private var cancelOperation: (() -> Void)?
    private var revision = UUID()
    private let worker = DispatchQueue(label: "com.macright.preview", qos: .userInitiated)
    private let executable: URL?
    typealias VolumeLookup = @Sendable (DiskImageClient, URL) throws -> [URL]
    private let lookup: VolumeLookup
    private var volumeEvents: AnyCancellable?
    private var pendingSync: Task<Void, Never>?
    private var syncAfterAction = false
    private var readingVolume: URL?

    init(executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "7zz"),
         mountedVolumes: @escaping VolumeLookup = { client, file in
             let path = file.resolvingSymlinksInPath().standardizedFileURL.path
             let known = try client.run(ImageRequest(action: .mounted)).mounts
             return known.first { $0.key.standardizedFileURL.path == path }?.value ?? []
         }) {
        self.executable = executable
        lookup = mountedVolumes
    }

    func clear() {
        revision = UUID()
        volumeEvents = nil
        pendingSync?.cancel()
        pendingSync = nil
        syncAfterAction = false
        readingVolume = nil
        cancelOperation?()
        cancelOperation = nil
        catalog = nil
        mounts = []
        status = ""
        error = ""
        password = ""
        size = nil
        modified = nil
        source = nil
        locked = nil
        busy = false
    }

    func dismissUnlock() {
        password = ""
        error = ""
        locked = nil
    }

    func cancel() {
        guard canCancel else { return }
        revision = UUID()
        cancelOperation?()
        cancelOperation = nil
        busy = false
        status = "操作已取消。"
        finishAction()
    }

    func open(_ file: URL, action: Action = .list, ready: @escaping @MainActor () -> Void = {}) {
        clear()
        source = file
        if ArchiveRequest.isImage(file) { observeVolumes() }
        run(action, ready: ready)
    }

    func refresh() {
        if let root = catalog?.mountedRoot { run(.readVolume, volume: root) }
        else { run(.list) }
    }

    // 仅在主程序浏览映像期间订阅系统通知。外部推出立即使旧目录失效，
    // 同一轮挂载、改名和切回应用产生的通知只触发一次后台查询。
    private func observeVolumes() {
        let center = NSWorkspace.shared.notificationCenter
        let names = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification]
        volumeEvents = Publishers.MergeMany(names.map { center.publisher(for: $0) } +
            [NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self else { return }
                if note.name == NSWorkspace.didUnmountNotification,
                   let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                    self.didUnmount(url)
                }
                self.pendingSync?.cancel()
                self.pendingSync = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 220_000_000) } catch { return }
                    self?.synchronizeMounts()
                }
            }
    }

    func didUnmount(_ volume: URL) {
        guard mounts.contains(where: { $0.path == volume.path }) else { return }
        if readingVolume?.path == volume.path { cancel() }
        updateMounts(mounts.filter { $0.path != volume.path })
    }

    private func updateMounts(_ points: [URL]) {
        let changed = mounts != points
        if changed { mounts = points }
        if let root = catalog?.mountedRoot, !points.contains(where: { $0.path == root.path }) {
            catalog = nil
            status = points.isEmpty ? "映像已推出。请重新挂载后浏览。" : "挂载点已变化，请重新选择宗卷。"
        } else if changed && !points.isEmpty {
            if locked == .mount { dismissUnlock() }
            status = "映像已挂载。点「浏览卷内文件」可读取当前内容。"
        } else if changed {
            status = "映像已推出。"
        }
    }

    private func finishAction() {
        readingVolume = nil
        if syncAfterAction {
            syncAfterAction = false
            synchronizeMounts()
        }
    }

    func synchronizeMounts() {
        guard let file = source, ArchiveRequest.isImage(file) else { return }
        guard !busy else { syncAfterAction = true; return }
        let token = revision
        worker.async { [weak self, lookup] in
            let scope = file.startAccessingSecurityScopedResource()
            defer { if scope { file.stopAccessingSecurityScopedResource() } }
            guard let points = try? lookup(DiskImageClient(), file) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == token else { return }
                self.updateMounts(points)
            }
        }
    }

    func run(_ action: Action, volume: URL? = nil, ready: @escaping @MainActor () -> Void = {}) {
        guard !busy, let file = source, let executable else { return }
        let isImage = ArchiveRequest.isImage(file)
        guard isImage || action == .list else { return }
        if action == .readVolume {
            guard let volume, mounts.contains(where: { $0.path == volume.path }) else { return }
            if !FileManager.default.isReadableFile(atPath: volume.path) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.directoryURL = volume
                panel.prompt = "确认映像目录"
                panel.message = "请选择挂载点“\(volume.lastPathComponent)”以读取映像文件。"
                guard panel.runModal() == .OK, let url = panel.url, file == source, !busy else { return }
                guard url.path == volume.path else { error = "请选择当前挂载点。"; return }
            }
        }
        let client = DiskImageClient()
        let image = DiskImageEngine()
        let reader = ArchiveEngine(executable: executable)
        cancelOperation = { client.cancel(); image.cancel(); reader.cancel() }
        let token = UUID()
        revision = token
        readingVolume = volume
        let secret = password.isEmpty ? nil : password
        let prior = catalog
        locked = nil
        error = ""
        // attach/detach 提交给系统后必须等待结果，不能把已完成的挂载误报为已取消。
        canCancel = action != .mount && action != .eject
        busy = true
        switch action {
        case .list, .readVolume: status = "正在读取目录…"
        case .mount: status = "正在挂载映像…"
        case .verify: status = "正在验证映像…"
        case .eject: status = "正在推出映像…"
        }
        worker.async { [weak self, lookup] in
            let scope = file.startAccessingSecurityScopedResource()
            defer { if scope { file.stopAccessingSecurityScopedResource() } }
            let details = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let bytes = details?.fileSize.map(Int64.init)
            var mounted: [URL]?
            if isImage && (action == .list || action == .verify) {
                mounted = try? lookup(client, file)
            }
            let result = Result { () throws -> (ArchiveCatalog?, String) in
                switch action {
                case .list:
                    if isImage && (try? image.isEncrypted(file)) == true {
                        return (nil, mounted?.isEmpty == false
                            ? "加密映像已挂载。点「浏览卷内文件」可选择要提取的内容。"
                            : "此映像已加密。请先挂载，再浏览卷内文件。")
                    }
                    let listing = try reader.listing(file, password: secret)
                    return (ArchiveCatalog(listing.members, preserving: prior, sourceInfo: listing.info), "")
                case .readVolume:
                    mounted = try lookup(client, file)
                    guard let volume, mounted?.contains(where: { $0.path == volume.path }) == true else {
                        throw ArchiveFailure.message("挂载状态已变化，请刷新映像。")
                    }
                    return (ArchiveCatalog(try reader.listMounted(volume), mountedRoot: volume, preserving: prior), "")
                case .verify:
                    try image.verify(file, password: secret)
                    return (nil, "验证通过。无内置校验值的映像仅检查结构和可读性。")
                case .mount:
                    mounted = try client.run(ImageRequest(action: .mount, source: file, password: secret)).urls
                    return (nil, "挂载完成。")
                case .eject:
                    _ = try client.run(ImageRequest(action: .eject, source: file))
                    mounted = []
                    return (nil, "已安全推出映像。")
                }
            }
            if case .failure = result, action == .mount || action == .eject {
                mounted = try? lookup(client, file)
            }
            let points = mounted
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == token else { return }
                self.busy = false
                defer { self.finishAction() }
                self.cancelOperation = nil
                self.size = bytes
                self.modified = details?.contentModificationDate
                self.status = ""
                if let points { self.updateMounts(points) }
                if isImage { self.password = "" }
                switch result {
                case .success(let (catalog, status)):
                    if let catalog { self.catalog = catalog }
                    if action == .list && catalog == nil { self.catalog = nil }
                    self.status = status
                    if catalog != nil { ready() }
                case .failure(ArchiveFailure.password):
                    if action == .list { self.catalog = nil }
                    self.locked = action
                    self.password = ""
                    self.error = secret == nil ? "" : "密码不正确或文件损坏，请重试。"
                case .failure(let failure):
                    if action == .list || action == .readVolume { self.catalog = nil }
                    if isImage && action == .list {
                        self.error = self.mounts.isEmpty
                            ? "无法直接读取此映像的目录。可先挂载，再浏览卷内文件。"
                            : "无法直接读取此映像的目录。请点「浏览卷内文件」。"
                    } else {
                        self.error = failure.localizedDescription
                    }
                }
            }
        }
    }
}
