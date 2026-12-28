import AppKit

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
    @Published private(set) var source: URL?
    @Published var password = ""
    private var cancelOperation: (() -> Void)?
    private var revision = UUID()
    private let worker = DispatchQueue(label: "com.macright.preview", qos: .userInitiated)
    private let executable: URL?

    init(executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "7zz")) {
        self.executable = executable
    }

    func clear() {
        revision = UUID()
        cancelOperation?()
        cancelOperation = nil
        catalog = nil
        mounts = []
        status = ""
        error = ""
        password = ""
        size = nil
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
    }

    func open(_ file: URL, action: Action = .list, ready: @escaping @MainActor () -> Void = {}) {
        clear()
        source = file
        run(action, ready: ready)
    }

    func run(_ action: Action, volume: URL? = nil, ready: @escaping @MainActor () -> Void = {}) {
        guard !busy, let file = source, let executable else { return }
        let isImage = ArchiveRequest.isImage(file)
        guard isImage || action == .list else { return }
        if action == .readVolume {
            guard let volume, mounts.contains(volume) else { return }
            if !FileManager.default.isReadableFile(atPath: volume.path) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.directoryURL = volume
                panel.prompt = "确认映像目录"
                panel.message = "请选择挂载点“\(volume.lastPathComponent)”以读取映像文件。"
                guard panel.runModal() == .OK, let url = panel.url, url.path == volume.path, file == source else { return }
            }
        }
        let client = DiskImageClient()
        let image = DiskImageEngine()
        let reader = ArchiveEngine(executable: executable)
        cancelOperation = { client.cancel(); image.cancel(); reader.cancel() }
        let token = UUID()
        revision = token
        let secret = password.isEmpty ? nil : password
        locked = nil
        error = ""
        // attach/detach 提交给系统后必须等待结果，不能把已完成的挂载误报为已取消。
        canCancel = action != .mount && action != .eject
        busy = true
        switch action {
        case .list, .readVolume: status = "正在读取目录…"; catalog = nil
        case .mount: status = "正在挂载映像…"
        case .verify: status = "正在验证映像…"
        case .eject: status = "正在推出映像…"
        }
        worker.async { [weak self] in
            let scope = file.startAccessingSecurityScopedResource()
            defer { if scope { file.stopAccessingSecurityScopedResource() } }
            let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            var mounted: [URL]?
            var encrypted = false
            if isImage && (action == .list || action == .verify) {
                if let known = try? client.run(ImageRequest(action: .mounted)).mounts {
                    let path = file.resolvingSymlinksInPath().standardizedFileURL.path
                    mounted = known.first { $0.key.standardizedFileURL.path == path }?.value ?? []
                }
                encrypted = (try? image.isEncrypted(file)) == true
            }
            let result = Result { () throws -> (ArchiveCatalog?, String) in
                switch action {
                case .list:
                    if encrypted {
                        return (nil, mounted?.isEmpty == false
                            ? "加密映像已挂载。点「浏览卷内文件」可选择要提取的内容。"
                            : "此映像已加密。请先挂载，再浏览卷内文件。")
                    }
                    let entries = try reader.list(file, password: secret)
                    return (ArchiveCatalog(entries), "")
                case .readVolume:
                    guard let volume, try client.contains(file, mount: volume) else {
                        throw ArchiveFailure.message("挂载状态已变化，请刷新映像。")
                    }
                    return (ArchiveCatalog(try reader.listMounted(volume), mountedRoot: volume), "")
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
            let points = mounted
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == token else { return }
                self.busy = false
                self.cancelOperation = nil
                self.size = bytes
                if let points { self.mounts = points }
                self.status = ""
                if isImage { self.password = "" }
                switch result {
                case .success(let (catalog, status)):
                    if let catalog { self.catalog = catalog }
                    if action == .eject && self.catalog?.mountedRoot != nil { self.catalog = nil }
                    self.status = status
                    if catalog != nil { ready() }
                case .failure(ArchiveFailure.password):
                    self.locked = action
                    self.password = ""
                    self.error = secret == nil ? "" : "密码不正确或文件损坏，请重试。"
                case .failure(let failure):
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
