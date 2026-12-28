import AppKit
import Combine
import UserNotifications

// 仅保存当前表单。任务提交后由应用级队列持有授权，切换窗口、重新选择文件不会改变已排队任务。
@MainActor
final class ArchiveModel: ObservableObject {
    @Published private(set) var inputs: [URL] = []
    @Published private(set) var destination: URL?
    @Published private(set) var extracting = false
    @Published private(set) var location = "source"
    @Published private(set) var format = ArchiveFormat.zip
    @Published var level = ArchiveLevel.normal
    @Published var here = false
    @Published var separate = false
    @Published var smart = true
    @Published var clean = true
    @Published var split = false
    @Published var splitMB = 100
    @Published var name = ""
    @Published var encrypted = false
    @Published var hideNames = true
    @Published var password = ""
    @Published var confirmation = ""
    @Published var reusePassword = false
    @Published private(set) var error = ""
    @Published private(set) var revision = UUID()
    @Published private(set) var submitted = UUID()
    @Published var notice: String?

    let queue: ArchiveQueue
    private var preferences = ArchivePreferences()
    private var sourceDirectory: URL?
    private var access: ArchiveDirectoryAccess?

    init(queue: ArchiveQueue? = nil) {
        self.queue = queue ?? ArchiveQueue()
    }

    func configure(_ prefs: ArchivePreferences) {
        guard prefs != preferences else { return }
        let old = preferences
        preferences = prefs
        queue.configure(prefs)
        if prefs.format != old.format { setFormat(ArchiveFormat(rawValue: prefs.format) ?? .zip) }
        if prefs.level != old.level || prefs.format != old.format {
            level = ArchiveLevel(rawValue: prefs.level) ?? .normal
        }
        if prefs.location != old.location { location = prefs.location; destination = nil }
        if prefs.here != old.here { here = prefs.here }
        if prefs.clean != old.clean { clean = prefs.clean }
        if prefs.smart != old.smart { smart = prefs.smart }
    }

    func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] allowed, error in
            guard !allowed else { return }
            DispatchQueue.main.async { [weak self] in
                self?.notice = error?.localizedDescription ?? "请在系统设置的“通知”中允许 MacRight+ 发送通知。"
            }
        }
    }

    func receive(_ url: URL) {
        guard url.scheme == ArchiveRequest.scheme else { return }
        do {
            let request = try ArchiveRequest.receive(url)
            // 应用由扩展唤起时，主窗口的配置读取可能尚未结束。
            configure(try Preferences.shared.menuConfiguration().archive)
            reset()
            let dir = request.resolveParent()
            access = ArchiveDirectoryAccess(dir)
            extracting = request.action.extracting
            setInputs(request.names.map { dir.appendingPathComponent($0) })
            sourceDirectory = dir
            switch request.action {
            case .encrypt:
                setFormat(.seven)
                encrypted = true
            case .separate: separate = true
            case .zip: start()
            case .here, .extract:
                here = request.action == .here
                if here { location = "source" }
                start()
            case .unpack, .pack: break
            }
        } catch { notice = error.localizedDescription }
    }

    private func baseName(_ url: URL) -> String {
        let stem: String
        if extracting, let suffix = ArchiveRequest.suffix(url) {
            stem = String(url.lastPathComponent.dropLast(suffix.count))
        } else {
            stem = url.hasDirectoryPath ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        }
        return MenuEntry.validFilename(stem) ? stem : "归档"
    }

    func setInputs(_ urls: [URL]) {
        inputs = urls
        sourceDirectory = urls.first?.deletingLastPathComponent()
        if sourceDirectory?.path != access?.url.path { access = nil }
        if urls.count < 2 { separate = false }
        name = urls.count == 1 ? baseName(urls[0]) : (urls.isEmpty ? "" : "归档")
        clearPasswords()
        error = ""
        revision = UUID()
    }

    func setExtracting(_ value: Bool) {
        guard value != extracting else { return }
        extracting = value
        let keep = !value || inputs.allSatisfy(ArchiveRequest.isArchive)
        let dir = sourceDirectory
        setInputs(keep ? inputs : [])
        if keep { sourceDirectory = dir }
        separate = false
        encrypted = false
        reusePassword = false
        split = false
    }

    func setDestination(_ url: URL?) {
        destination = url
        error = ""
    }

    func setFormat(_ value: ArchiveFormat) {
        format = value
        error = ""
        hideNames = value == .seven
        if !value.supportsEncryption {
            clearPasswords()
            encrypted = false
            split = false
            if level == .store { level = .normal }
        }
    }

    func reset() {
        extracting = false
        setInputs([])
        destination = nil
        location = preferences.location
        here = preferences.here
        smart = preferences.smart
        clean = preferences.clean
        separate = false
        split = false
        splitMB = 100
        encrypted = false
        reusePassword = false
        level = ArchiveLevel(rawValue: preferences.level) ?? .normal
        setFormat(ArchiveFormat(rawValue: preferences.format) ?? .zip)
    }

    func clearPasswords() {
        password = ""
        confirmation = ""
    }

    private func validate() throws {
        guard let source = sourceDirectory, source.isFileURL, !inputs.isEmpty,
              inputs.allSatisfy({ $0.isFileURL && $0.deletingLastPathComponent().path == source.path }) else {
            throw SettingsError("请选择同一目录中的项目。")
        }
        guard !extracting || inputs.allSatisfy(ArchiveRequest.isArchive) else {
            throw SettingsError("请选择支持的压缩包，分卷包只选 .001 首卷。")
        }
        if !extracting && !separate && !MenuEntry.validFilename(name) {
            throw SettingsError("请输入有效的文件名，不能包含路径。")
        }
        if !extracting && split && (!format.supportsEncryption || !(1...65536).contains(splitMB)) {
            throw SettingsError("ZIP 和 7Z 支持分卷，每卷大小为 1 至 65536 MiB。")
        }
        if !extracting && encrypted {
            guard format.supportsEncryption else { throw SettingsError("请使用 ZIP 或 7Z 加密。") }
            guard !password.isEmpty else { throw SettingsError("请填写密码。") }
            guard password.utf8.elementsEqual(confirmation.utf8) else { throw SettingsError("两次输入的密码不一致。") }
            if format == .zip && !password.utf8.allSatisfy({ (32...126).contains($0) }) {
                throw SettingsError("ZIP 密码仅支持可打印的半角 ASCII 字符。中文密码请改用 7Z。")
            }
        }
        let limit = extracting ? ArchiveEngine.extractionPasswordLimit : ArchiveEngine.creationPasswordLimit
        if password.rangeOfCharacter(from: .controlCharacters) != nil || password.utf16.count > limit {
            throw SettingsError("密码不能包含控制字符，最多 \(limit) 个 UTF-16 编码单元。")
        }
    }

    // 预先按输入顺序生成独立任务。并行时相同主文件名保留原后缀以便区分。
    func makeJobs(in output: URL) throws -> [ArchiveJob] {
        try validate()
        let individual = extracting || separate
        let groups = individual ? inputs.map { [$0] } : [inputs]
        let stems = groups.map { group in
            individual ? baseName(group[0]) : name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let counts = Dictionary(grouping: stems, by: { $0.lowercased() })
        return groups.enumerated().map { i, group in
            let collision = (counts[stems[i].lowercased()]?.count ?? 0) > 1
            let title = !extracting && collision ? group[0].lastPathComponent : stems[i]
            let withPassword = extracting ? (groups.count == 1 || reusePassword) : encrypted
            return ArchiveJob(inputs: group, destination: output, format: format, level: format == .tar ? .store : level,
                              name: title, password: withPassword && !password.isEmpty ? password : nil,
                              hideNames: encrypted && format == .seven && hideNames,
                              extracting: extracting, here: extracting && here,
                              splitMB: !extracting && split ? splitMB : nil, smart: extracting && !here && smart,
                              clean: !extracting && clean)
        }
    }

    private func chooseFolder(_ url: URL, source: Bool) -> URL? {
        let panel = NSOpenPanel()
        panel.directoryURL = url
        panel.message = source ? "请选择“\(url.lastPathComponent)”以允许读取所选项目及分卷。"
                               : "请选择保存位置，已有文件会保留。"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = !source
        panel.prompt = source ? "确认原目录" : "选择保存位置"
        let token = revision
        guard panel.runModal() == .OK, token == revision else { return nil }
        return panel.url
    }

    private func outputFolder(_ source: URL) throws -> URL? {
        let fm = FileManager.default
        let multipleParts = extracting && inputs.contains { $0.pathExtension == "001" }
        if !fm.isReadableFile(atPath: inputs[0].path) || (multipleParts && !fm.isReadableFile(atPath: source.path)) {
            guard let dir = chooseFolder(source, source: true) else { return nil }
            guard dir.standardizedFileURL.path == source.standardizedFileURL.path,
                  fm.isReadableFile(atPath: inputs[0].path) else {
                throw SettingsError("无法读取所选项目，请检查原目录权限或重新选择文件。")
            }
            access = ArchiveDirectoryAccess(dir)
        }
        var output = destination ?? source
        if destination == nil, ["desktop", "downloads"].contains(location), let home = getpwuid(getuid())?.pointee.pw_dir {
            output = URL(fileURLWithPath: String(cString: home), isDirectory: true)
                .appendingPathComponent(location == "desktop" ? "Desktop" : "Downloads", isDirectory: true)
        }
        if (destination == nil && location == "choose") || !fm.isWritableFile(atPath: output.path) {
            guard let dir = chooseFolder(output, source: false) else { return nil }
            guard fm.isWritableFile(atPath: dir.path) else { throw SettingsError("保存位置不可写，请选择其他目录。") }
            output = dir
            destination = dir
        }
        return output
    }

    func start() {
        error = ""
        do {
            try validate()
            guard let source = sourceDirectory, let output = try outputFolder(source) else { return }
            try queue.enqueue(makeJobs(in: output), access: access)
            reset()
            submitted = UUID()
        } catch { self.error = error.localizedDescription }
    }
}
