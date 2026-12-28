import AppKit
import Combine

enum ArchivePhase { case editing, running, cancelling, password, failed, finished }

// 单个前台任务。窗口关闭或切换设置页时，模型和引擎仍由应用持有。
@MainActor
final class ArchiveModel: ObservableObject {
    @Published private(set) var inputs: [URL] = []
    @Published private(set) var destination: URL?
    @Published private(set) var extracting = false
    @Published var here = false
    @Published private(set) var format = ArchiveFormat.zip
    @Published var level = ArchiveLevel.normal
    @Published var name = ""
    @Published var encrypted = false
    @Published var hideNames = true
    @Published var password = ""
    @Published var confirmation = ""
    @Published private(set) var phase = ArchivePhase.editing
    @Published private(set) var progress: Double = -1
    @Published private(set) var results: [URL] = []
    @Published private(set) var error = ""
    @Published private(set) var revision = UUID()
    @Published private(set) var status = ""
    @Published var notice: String?

    private var sourceDirectory: URL?
    private var finderScope: URL? {
        didSet { oldValue?.stopAccessingSecurityScopedResource() }
    }
    private var engine: ArchiveEngine?
    private let worker = DispatchQueue(label: "com.macright.archive", qos: .userInitiated)
    var busy: Bool { phase == .running || phase == .cancelling }
    var quitWhenStopped = false

    func receive(_ url: URL) {
        guard url.scheme == ArchiveRequest.scheme else { return }
        do {
            let request = try ArchiveRequest.receive(url)
            guard !busy else {
                notice = "正在处理另一项任务，请完成或取消后重新打开右键菜单。"
                return
            }
            reset()
            let dir = request.resolveParent()
            if dir.startAccessingSecurityScopedResource() { finderScope = dir }
            extracting = request.action.extracting
            setInputs(request.names.map { dir.appendingPathComponent($0) })
            sourceDirectory = dir
            switch request.action {
            case .encrypt:
                setFormat(.seven)
                encrypted = true
            case .zip, .here, .extract:
                here = request.action == .here
                start()
            case .unpack, .pack: break
            }
        } catch { notice = error.localizedDescription }
    }

    func setInputs(_ urls: [URL]) {
        guard !busy else { return }
        inputs = urls
        sourceDirectory = urls.first?.deletingLastPathComponent()
        if sourceDirectory?.path != finderScope?.path { finderScope = nil }
        edit()
        if let first = urls.first, urls.count == 1 {
            if extracting, let suffix = ArchiveRequest.suffix(first) {
                name = String(first.lastPathComponent.dropLast(suffix.count))
            } else {
                name = first.hasDirectoryPath ? first.lastPathComponent : first.deletingPathExtension().lastPathComponent
            }
        } else {
            name = urls.isEmpty ? "" : "归档"
        }
        if !name.isEmpty && !MenuEntry.validFilename(name) { name = "归档" }
    }

    func setExtracting(_ value: Bool) {
        guard !busy, value != extracting else { return }
        extracting = value
        let keep = !value || (inputs.count == 1 && ArchiveRequest.isArchive(inputs[0]))
        let dir = sourceDirectory
        setInputs(keep ? inputs : [])
        if keep { sourceDirectory = dir }
    }

    func setDestination(_ url: URL?) {
        guard !busy else { return }
        destination = url
        error = ""
    }

    func setFormat(_ value: ArchiveFormat) {
        guard !busy else { return }
        format = value
        error = ""
        hideNames = value == .seven
        if !value.supportsEncryption {
            clearPasswords()
            encrypted = false
            if level == .store { level = .normal }
        }
    }

    func reset() {
        guard !busy else { return }
        inputs = []
        finderScope = nil
        destination = nil
        sourceDirectory = nil
        extracting = false
        here = false
        format = .zip
        level = .normal
        name = ""
        encrypted = false
        hideNames = true
        edit()
    }

    func edit() {
        guard !busy else { return }
        clearPasswords()
        phase = .editing
        progress = -1
        error = ""
        status = ""
        revision = UUID()
        results = []
    }

    func clearPasswords() {
        password = ""
        confirmation = ""
    }

    private func makeJob() throws -> ArchiveJob {
        guard let source = sourceDirectory, source.isFileURL, !inputs.isEmpty,
              inputs.allSatisfy({ $0.isFileURL && $0.deletingLastPathComponent().path == source.path }) else {
            throw SettingsError("请选择同一目录中的项目。")
        }
        guard !extracting || (inputs.count == 1 && ArchiveRequest.isArchive(inputs[0])) else {
            throw SettingsError("解压时请选择一个 ZIP、7Z、RAR 或 TAR 系列压缩包。")
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MenuEntry.validFilename(title) else { throw SettingsError("请输入有效的文件名，不能包含路径。") }
        if !extracting && encrypted {
            guard format.supportsEncryption else { throw SettingsError("请使用 ZIP 或 7Z 加密。") }
            guard !password.isEmpty else { throw SettingsError("请填写密码。") }
            guard password.utf8.elementsEqual(confirmation.utf8) else { throw SettingsError("两次输入的密码不一致。") }
            if format == .zip && !password.utf8.allSatisfy({ (32...126).contains($0) }) {
                throw SettingsError("ZIP 密码仅支持可打印的半角 ASCII 字符。中文密码请改用 7Z。")
            }
        }
        let secret = (extracting || encrypted) && !password.isEmpty ? password : nil
        let limit = extracting ? ArchiveEngine.extractionPasswordLimit : ArchiveEngine.creationPasswordLimit
        if let secret, secret.rangeOfCharacter(from: .controlCharacters) != nil || secret.utf16.count > limit {
            throw SettingsError("密码不能包含控制字符，最多 \(limit) 个 UTF-16 编码单元。")
        }
        let output = destination ?? source
        guard output.isFileURL else { throw SettingsError("请选择本机或已挂载的文件夹。") }
        return ArchiveJob(inputs: inputs, destination: output, format: format, level: format == .tar ? .store : level,
                          name: title, password: secret, hideNames: encrypted && format == .seven && hideNames,
                          extracting: extracting, here: extracting && here)
    }

    func start() {
        guard !busy else { return }
        error = ""
        let job: ArchiveJob
        do { job = try makeJob() }
        catch { self.error = error.localizedDescription; return }
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "7zz") else {
            error = "压缩引擎缺失，请重新安装 MacRight+。"
            return
        }

        // 若访达没有传递可用的目录权限，只请求授权原目录，不扩大应用的沙盒例外。
        if let source = sourceDirectory, let first = job.inputs.first,
           !FileManager.default.isReadableFile(atPath: first.path) {
            let panel = NSOpenPanel()
            panel.directoryURL = source
            panel.message = "请选择“\(source.lastPathComponent)”以允许读取所选项目。"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.prompt = "确认原目录"
            let token = revision
            guard panel.runModal() == .OK, token == revision, let dir = panel.url else { return }
            guard dir.standardizedFileURL.path == source.standardizedFileURL.path,
                  FileManager.default.isReadableFile(atPath: first.path) else {
                error = "无法读取所选项目，请检查原目录权限或重新选择文件。"
                return
            }
            sourceDirectory = dir
        }
        // 单独选择文件时，沙盒不一定有权在它旁边创建新文件。
        if !FileManager.default.isWritableFile(atPath: job.destination.path) {
            let panel = NSOpenPanel()
            panel.directoryURL = job.destination
            panel.message = "请确认允许 MacRight+ 写入此文件夹，或选择其他保存位置。"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "选择保存位置"
            let token = revision
            guard panel.runModal() == .OK, token == revision, let dir = panel.url else { return }
            guard FileManager.default.isWritableFile(atPath: dir.path) else {
                error = "该位置不可写，请选择其他文件夹。"
                return
            }
            setDestination(dir)
            start()
            return
        }
        let engine = ArchiveEngine(executable: executable)
        self.engine = engine
        phase = .running
        progress = -1
        clearPasswords()
        status = "\(inputs.count) 个项目 · \(job.destination.path)"
        let token = UUID()
        revision = token
        worker.async { [weak self] in
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .suddenTerminationDisabled],
                                                                 reason: "MacRight+ 压缩与解压")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let result = Result {
                try engine.run(job) { value in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.revision == token, self.phase == .running else { return }
                        self.progress = value
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == token else { return }
                self.engine = nil
                self.status = ""
                if self.quitWhenStopped {
                    self.quitWhenStopped = false
                    NSApp.reply(toApplicationShouldTerminate: true)
                    return
                }
                switch result {
                case .success(let urls):
                    self.phase = .finished
                    self.results = urls
                    self.status = job.extracting ? "已解压到所选位置，原压缩包已保留。" : "压缩包已创建，原文件已保留。"
                    if (try? Preferences.shared.menuConfiguration().selectNewFile) == true { self.reveal() }
                case .failure(ArchiveFailure.password) where job.extracting:
                    self.phase = .password
                    if job.password != nil { self.error = "密码不正确或文件损坏，请检查后重试。" }
                case .failure(ArchiveFailure.cancelled):
                    self.phase = .failed
                    self.status = ArchiveFailure.cancelled.localizedDescription
                case .failure(let failure):
                    self.phase = .failed
                    self.error = failure.localizedDescription
                }
            }
        }
    }

    func cancel() {
        guard phase == .running else { return }
        phase = .cancelling
        engine?.cancel()
    }

    func reveal() {
        guard !results.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(results)
    }
}
