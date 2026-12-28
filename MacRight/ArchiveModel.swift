import AppKit
import Combine
import UserNotifications

enum ArchiveOpenMode: String, CaseIterable {
    case folder, here, preview, ask
}

// 用户主动选择记住的目录仅保存在主程序的偏好中，不随菜单配置或备份导出。
@MainActor
final class ArchiveFolderGrants: ObservableObject {
    static let shared = ArchiveFolderGrants(defaults: .standard)
    private static let key = "ArchiveFolderGrants.v1"
    private static let limit = 24
    private struct Entry: Codable {
        let path: String
        let inode: UInt64
        let bookmark: Data
    }
    private let defaults: UserDefaults?
    @Published private var entries: [Entry]
    var count: Int { entries.count }

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        let saved = defaults?.data(forKey: Self.key).flatMap { try? PropertyListDecoder().decode([Entry].self, from: $0) }
        entries = Array((saved ?? []).prefix(Self.limit))
    }

    private func save(_ values: [Entry]) {
        entries = values
        if values.isEmpty { defaults?.removeObject(forKey: Self.key) }
        else if let data = try? PropertyListEncoder().encode(values) { defaults?.set(data, forKey: Self.key) }
    }

    func clear() { save([]) }

    private func directoryID(_ url: URL, path: String) -> UInt64? {
        guard url.isFileURL, url.standardizedFileURL.path == path, !["/", "/Volumes"].contains(path) else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              FileManager.default.isWritableFile(atPath: url.path) else { return nil }
        return info.st_ino
    }

    func remember(_ selected: URL, for source: URL) throws {
        let path = source.standardizedFileURL.path
        guard let inode = directoryID(selected, path: path) else { throw SettingsError("只能记住压缩包所在的可写目录。") }
        let data = try selected.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let entry = Entry(path: path, inode: inode, bookmark: data)
        save([entry] + entries.filter { $0.path != path }.prefix(Self.limit - 1))
    }

    func resolve(_ source: URL) -> ArchiveDirectoryAccess? {
        let path = source.standardizedFileURL.path
        guard let entry = entries.first(where: { $0.path == path }) else { return nil }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: entry.bookmark,
                              options: [.withSecurityScope, .withoutMounting, .withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale),
           !stale, url.standardizedFileURL.path == path {
            let access = ArchiveDirectoryAccess(url)
            if directoryID(url, path: path) == entry.inode { return access }
        }
        save(entries.filter { $0.path != path })
        return nil
    }
}

enum ArchiveMode: String {
    case pack = "压缩文件", unpack = "解压文件", preview = "预览与提取", convert = "格式转换"
    case makeImage = "创建映像", browseImage = "浏览映像"
    var image: Bool { self == .makeImage || self == .browseImage }
    var browser: Bool { self == .preview || self == .browseImage }
    var single: Bool { browser || self == .convert }
}

// 仅保存当前表单。任务提交后由应用级队列持有授权，切换窗口、重新选择文件不会改变已排队任务。
@MainActor
final class ArchiveModel: ObservableObject {
    @Published private(set) var inputs: [URL] = []
    @Published private(set) var destination: URL?
    @Published private(set) var mode = ArchiveMode.pack
    var extracting: Bool { mode == .unpack || mode.browser }
    @Published var sourcePassword = ""
    @Published var imageFormat = "DMG"
    @Published var imageMode = "compressed"
    let browser: ArchiveBrowser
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

    init(queue: ArchiveQueue? = nil, browser: ArchiveBrowser? = nil) {
        self.queue = queue ?? ArchiveQueue()
        self.browser = browser ?? ArchiveBrowser()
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
            switch request.action {
            case .browseImage, .mount, .eject, .verifyImage, .extractImage: mode = .browseImage
            case .makeImage: mode = .makeImage
            case .convert: mode = .convert
            case .preview, .test: mode = .preview
            default: mode = request.action.extracting ? .unpack : .pack
            }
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
            case .preview, .browseImage: preview()
            case .extractImage: preview(extractWhenReady: true)
            case .mount: preview(.mount)
            case .eject: preview(.eject)
            case .verifyImage: preview(.verify)
            case .test: testArchive()
            case .unpack, .pack, .makeImage, .convert: break
            }
        } catch { notice = error.localizedDescription }
    }

    // 系统“打开方式”只接收本机文件。操作来自本机设置，保存位置来自偏好或用户选择。
    // 访达扩展的单次交接链接仍由 receive 单独校验，不能作为文件或选项传入。
    func openFiles(_ urls: [URL], mode action: ArchiveOpenMode) {
        notice = nil
        var files = [URL]()
        var seen = Set<String>()
        for url in urls {
            guard url.isFileURL, url.baseURL == nil, [nil, "", "localhost"].contains(url.host),
                  url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
                  url.path.hasPrefix("/"), !url.path.hasPrefix("//"), !url.pathComponents.contains(".."),
                  !["/", "/Volumes"].contains(url.deletingLastPathComponent().standardizedFileURL.path),
                  !url.hasDirectoryPath, ArchiveEngine.validComponent(url.lastPathComponent),
                  ArchiveRequest.openSuffix(url) != nil || ArchiveRequest.isImage(url) else {
                notice = "请打开本机支持的压缩包或磁盘映像，分卷包请只打开 .001 首卷。"
                return
            }
            guard seen.insert(url.standardizedFileURL.path).inserted else { continue }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                notice = "无法打开“\(url.lastPathComponent)”。请检查文件是否可访问，不支持文件夹、链接或特殊文件。"
                return
            }
            files.append(url)
        }
        guard !files.isEmpty else { notice = "请选择要打开的文件。"; return }
        let image = files.contains(where: ArchiveRequest.isImage)
        guard !image || files.count == 1 else {
            notice = "请单独打开一个 DMG 或 ISO 映像。"
            return
        }

        reset()
        if image || (action == .preview && files.count == 1) {
            mode = image ? .browseImage : .preview
            setInputs(files)
            preview()
            return
        }
        mode = .unpack
        setInputs(files)
        switch action {
        case .ask: break
        case .preview: notice = "预览时请只打开一个压缩包。已将这些文件放入批量解压表单，等待确认。"
        case .folder, .here:
            here = action == .here
            if here { location = "source" }
            start(openingFiles: true)
        }
    }

    private func baseName(_ url: URL) -> String {
        let stem: String
        if (extracting || mode == .convert), let suffix = ArchiveRequest.openSuffix(url) {
            stem = String(url.lastPathComponent.dropLast(suffix.count))
        } else {
            stem = url.hasDirectoryPath ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        }
        return MenuEntry.validFilename(stem) ? stem : "归档"
    }

    func setInputs(_ urls: [URL]) {
        browser.clear()
        inputs = urls
        sourceDirectory = urls.first?.deletingLastPathComponent()
        if sourceDirectory?.standardizedFileURL.path != access?.url.standardizedFileURL.path { access = nil }
        if urls.count < 2 { separate = false }
        name = urls.count == 1 ? baseName(urls[0]) : (urls.isEmpty ? "" : "归档")
        clearPasswords()
        if mode == .convert, let first = urls.first {
            setFormat(ArchiveRequest.openSuffix(first)?.hasPrefix(".zip") == true ? .seven : .zip)
        }
        error = ""
        revision = UUID()
    }

    func setExtracting(_ value: Bool) {
        setMode(value ? .unpack : .pack)
    }

    func setMode(_ value: ArchiveMode) {
        guard mode != value else { return }
        let keep: Bool
        switch value {
        case .browseImage: keep = inputs.count == 1 && ArchiveRequest.isImage(inputs[0])
        case .preview, .convert: keep = inputs.count == 1 && ArchiveRequest.openSuffix(inputs[0]) != nil
        case .unpack: keep = inputs.allSatisfy { ArchiveRequest.openSuffix($0) != nil }
        default: keep = !mode.image || value.image
        }
        mode = value
        let dir = sourceDirectory
        setInputs(keep ? inputs : [])
        if keep { sourceDirectory = dir }
        separate = false
        encrypted = false
        reusePassword = false
        split = false
        if value.browser && keep { preview() }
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
            password = ""
            confirmation = ""
            encrypted = false
            split = false
            if level == .store { level = .normal }
        }
    }

    func reset() {
        mode = .pack
        imageFormat = "DMG"
        imageMode = "compressed"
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
        sourcePassword = ""
        browser.password = ""
    }

    private func validate() throws {
        guard let source = sourceDirectory, source.isFileURL, !inputs.isEmpty,
              inputs.allSatisfy({ $0.isFileURL && (mode == .unpack || $0.deletingLastPathComponent().path == source.path) }) else {
            throw SettingsError("请选择同一目录中的项目。")
        }
        guard !mode.single || inputs.count == 1 else { throw SettingsError("请只选择一个文件。") }
        if mode == .browseImage {
            guard ArchiveRequest.isImage(inputs[0]) else { throw SettingsError("请选择 DMG 或 ISO 映像。") }
        } else if (extracting || mode == .convert) && !inputs.allSatisfy({ ArchiveRequest.openSuffix($0) != nil }) {
            throw SettingsError("请选择支持的压缩包，分卷包只选 .001 首卷。")
        }
        if mode.browser, browser.catalog?.hasSelection != true { throw SettingsError("请勾选需要提取的内容。") }
        if !extracting && !separate && !MenuEntry.validFilename(name) {
            throw SettingsError("请输入有效的文件名，不能包含路径。")
        }
        if !extracting && split && (!format.supportsEncryption || !(1...65536).contains(splitMB)) {
            throw SettingsError("ZIP 和 7Z 支持分卷，每卷大小为 1 至 65536 MiB。")
        }
        if !extracting && encrypted {
            guard mode == .makeImage ? imageFormat == "DMG" : format.supportsEncryption else {
                throw SettingsError("所选格式不支持密码保护。")
            }
            guard !password.isEmpty else { throw SettingsError("请填写密码。") }
            guard password.utf8.elementsEqual(confirmation.utf8) else { throw SettingsError("两次输入的密码不一致。") }
            if mode != .makeImage && format == .zip && !password.utf8.allSatisfy({ (32...126).contains($0) }) {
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
        return makeJobs(for: inputs, in: output)
    }

    private func makeJobs(for files: [URL], in output: URL) -> [ArchiveJob] {
        let individual = extracting || (mode == .pack && separate)
        let groups = individual ? files.map { [$0] } : [files]
        let stems = groups.map { group in
            individual ? baseName(group[0]) : name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let counts = Dictionary(grouping: stems, by: { $0.lowercased() })
        return groups.enumerated().map { i, group in
            let collision = (counts[stems[i].lowercased()]?.count ?? 0) > 1
            let title = !extracting && collision ? group[0].lastPathComponent : stems[i]
            let withPassword = extracting ? (inputs.count == 1 || reusePassword) : encrypted
            let credential = mode == .preview ? browser.password : password
            let image = mode == .makeImage ? ImageCreation(format: imageFormat, mode: imageMode) : nil
            let inPlace = extracting && here && mode != .browseImage
            return ArchiveJob(inputs: group, destination: output, format: format, level: format == .tar ? .store : level,
                              name: title, password: withPassword && !credential.isEmpty ? credential : nil,
                              hideNames: encrypted && format == .seven && hideNames,
                              extracting: extracting, here: inPlace,
                              splitMB: !extracting && split ? splitMB : nil, smart: extracting && mode != .browseImage && !here && smart,
                              clean: !extracting && clean, selectedPaths: mode.browser ? browser.catalog?.selection : nil,
                              converting: mode == .convert, sourcePassword: mode == .convert && !sourcePassword.isEmpty ? sourcePassword : nil,
                              image: image, mountedRoot: browser.catalog?.mountedRoot)
        }
    }

    private func chooseFolder(_ url: URL, source: Bool, canRemember: Bool = false) -> URL? {
        let panel = NSOpenPanel()
        panel.directoryURL = url
        panel.message = source ? "请选择“\(url.lastPathComponent)”以允许读取所选项目及分卷。"
                               : "请选择保存位置，已有文件会保留。"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = !source
        panel.prompt = source ? "确认原目录" : "选择保存位置"
        let remember = NSButton(checkboxWithTitle: "记住此目录，今后允许直接解压到这里", target: nil, action: nil)
        if canRemember {
            panel.message = "请选择压缩包所在的目录“\(url.lastPathComponent)”以授权解压。仅可记住该目录。"
            remember.state = .off
            remember.sizeToFit()
            panel.accessoryView = remember
            panel.isAccessoryViewDisclosed = true
        }
        let token = revision
        guard panel.runModal() == .OK, token == revision, let selected = panel.url else { return nil }
        if canRemember && remember.state == .on {
            do { try ArchiveFolderGrants.shared.remember(selected, for: url) }
            catch { notice = "未能记住此目录。\(error.localizedDescription)" }
        }
        return selected
    }

    private func authorizeSource(_ source: URL, files: [URL]? = nil, canRemember: Bool = false) throws -> Bool {
        let fm = FileManager.default
        let files = files ?? inputs
        let multipleParts = (extracting || mode == .convert) && files.contains { $0.pathExtension == "001" }
        func readable() -> Bool {
            files.allSatisfy { fm.isReadableFile(atPath: $0.path) } && (!multipleParts || fm.isReadableFile(atPath: source.path))
        }
        if !readable() {
            guard let dir = chooseFolder(source, source: true, canRemember: canRemember) else { return false }
            guard dir.standardizedFileURL.path == source.standardizedFileURL.path,
                  readable() else {
                throw SettingsError("无法读取所选项目，请检查原目录权限或重新选择文件。")
            }
            access = ArchiveDirectoryAccess(dir)
        }
        return true
    }

    func preview(_ action: ArchiveBrowser.Action = .list, extractWhenReady: Bool = false) {
        guard mode.browser, let file = inputs.first, let source = sourceDirectory else { return }
        do {
            guard try authorizeSource(source) else { return }
            error = ""
            browser.open(file, action: action) { [weak self] in
                if extractWhenReady { self?.start() }
            }
        } catch { self.error = error.localizedDescription }
    }

    func testArchive() {
        guard inputs.count == 1, let file = inputs.first, ArchiveRequest.openSuffix(file) != nil,
              let source = sourceDirectory else { return }
        do {
            guard try authorizeSource(source) else { return }
            let secret = mode == .preview ? browser.password : password
            let test = ArchiveJob(inputs: [file], destination: source, format: format, level: level,
                                  name: baseName(file), password: secret.isEmpty ? nil : secret,
                                  hideNames: false, extracting: true, here: false, testing: true)
            try queue.enqueue([test], access: access)
            reset()
            submitted = UUID()
        } catch { self.error = error.localizedDescription }
    }

    private func outputFolder(_ source: URL, files: [URL], openingFiles: Bool) throws -> URL? {
        let fm = FileManager.default
        let canRemember = openingFiles && location == "source" && destination == nil
        if canRemember, !fm.isWritableFile(atPath: source.path), let grant = ArchiveFolderGrants.shared.resolve(source) {
            access = grant
        }
        guard try authorizeSource(source, files: files, canRemember: canRemember) else { return nil }
        var output = destination ?? source
        if destination == nil, ["desktop", "downloads"].contains(location), let home = getpwuid(getuid())?.pointee.pw_dir {
            output = URL(fileURLWithPath: String(cString: home), isDirectory: true)
                .appendingPathComponent(location == "desktop" ? "Desktop" : "Downloads", isDirectory: true)
        }
        if (destination == nil && location == "choose") || !fm.isWritableFile(atPath: output.path) {
            guard let dir = chooseFolder(output, source: false, canRemember: canRemember) else { return nil }
            guard fm.isWritableFile(atPath: dir.path) else { throw SettingsError("保存位置不可写，请选择其他目录。") }
            output = dir
            if location != "source" || destination != nil { destination = dir }
        }
        return output
    }

    func start() { start(openingFiles: false) }

    private func start(openingFiles: Bool) {
        error = ""
        do {
            try validate()
            // 同时打开多个目录中的压缩包时，按各自的父目录申请授权。全部确认后再入队，
            // 避免用户在后一个目录取消时，前面的压缩包已经被解压。
            let groups = Dictionary(grouping: inputs) { $0.deletingLastPathComponent().path }
            var pending: [([ArchiveJob], ArchiveDirectoryAccess?)] = []
            var seen = Set<String>()
            for file in inputs {
                let parent = file.deletingLastPathComponent()
                guard seen.insert(parent.path).inserted, let files = groups[parent.path] else { continue }
                let source = groups.count == 1 ? sourceDirectory ?? parent : parent
                guard let output = try outputFolder(source, files: files, openingFiles: openingFiles) else { return }
                let granted = access?.url.standardizedFileURL.path == parent.standardizedFileURL.path ? access : nil
                pending.append((makeJobs(for: files, in: output), granted))
            }
            for (jobs, granted) in pending {
                try queue.enqueue(jobs, access: granted)
            }
            reset()
            submitted = UUID()
        } catch { self.error = error.localizedDescription }
    }
}
