import AppKit
import Combine
import UserNotifications

enum ArchiveOpenMode: String, CaseIterable {
    case folder, here, preview, ask

    static let preferenceKey = "archiveDoubleClickAction"

    func usesMainWindow(for files: [URL]) -> Bool {
        self == .preview || self == .ask || files.contains(where: ArchiveRequest.isImage)
    }
}

// 在显示窗口前完成分流。访达扩展的一次性链接只在这里验证和消费一次。
enum ArchiveInput {
    case documents([URL], ArchiveOpenMode)
    case finder(ArchiveRequest)

    init(_ urls: [URL], store: Preferences = .shared, defaults: UserDefaults = .standard) throws {
        if urls.count == 1, let url = urls.first, url.scheme == ArchiveRequest.scheme {
            self = .finder(try ArchiveRequest.receive(url, store: store))
        } else {
            guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { throw SettingsError("请选择本机文件。") }
            let mode = defaults.string(forKey: ArchiveOpenMode.preferenceKey)
                .flatMap(ArchiveOpenMode.init(rawValue:)) ?? .folder
            self = .documents(urls, mode)
        }
    }

    var runsInBackground: Bool {
        switch self {
        case .documents(let files, let mode): return !mode.usesMainWindow(for: files)
        case .finder(let request):
            return request.action == .zip || request.action == .extract || request.action == .here
        }
    }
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
        let volumeID: String?
        let bookmark: Data
    }
    private let defaults: UserDefaults?
    @Published private var entries: [Entry]
    fileprivate let invalidated = PassthroughSubject<Set<String>, Never>()
    var count: Int { entries.count }
    var paths: [String] { entries.map(\.path) }

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        let saved = defaults?.data(forKey: Self.key).flatMap { try? PropertyListDecoder().decode([Entry].self, from: $0) }
        var known = Set<String>()
        entries = Array((saved ?? []).filter {
            $0.path.hasPrefix("/") && !["/", "/Volumes"].contains($0.path) &&
            !$0.bookmark.isEmpty && known.insert($0.path).inserted
        }.prefix(Self.limit))
    }

    private func save(_ values: [Entry]) {
        let removed = Set(entries.filter { old in !values.contains { $0.path == old.path && $0.bookmark == old.bookmark } }
            .map(\.path))
        entries = values
        if values.isEmpty { defaults?.removeObject(forKey: Self.key) }
        else if let data = try? PropertyListEncoder().encode(values) { defaults?.set(data, forKey: Self.key) }
        if !removed.isEmpty { invalidated.send(removed) }
    }

    func clear() { save([]) }
    func remove(_ path: String) { save(entries.filter { $0.path != path }) }
    func add(_ selected: URL) throws { try remember(selected, for: selected) }

    private func directoryID(_ url: URL, path: String) -> UInt64? {
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host), !url.pathComponents.contains(".."),
              url.standardizedFileURL.path == path, !["/", "/Volumes"].contains(path) else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              FileManager.default.isWritableFile(atPath: url.path) else { return nil }
        return info.st_ino
    }

    func remember(_ selected: URL, for source: URL) throws {
        let path = source.standardizedFileURL.path
        let scope = selected.startAccessingSecurityScopedResource()
        defer { if scope { selected.stopAccessingSecurityScopedResource() } }
        guard source.isFileURL, let inode = directoryID(selected, path: path) else { throw SettingsError("只能记住所选的可写目录。") }
        let data = try selected.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let volume = try? selected.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let entry = Entry(path: path, inode: inode, volumeID: volume, bookmark: data)
        save([entry] + entries.filter { $0.path != path }.prefix(Self.limit - 1))
    }

    func resolve(_ source: URL) -> ArchiveDirectoryAccess? {
        guard source.isFileURL, [nil, "", "localhost"].contains(source.host),
              !source.pathComponents.contains("..") else { return nil }
        let path = source.standardizedFileURL.path
        guard let entry = entries.first(where: { $0.path == path }) else { return nil }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: entry.bookmark,
                              options: [.withSecurityScope, .withoutMounting, .withoutUI],
                              relativeTo: nil, bookmarkDataIsStale: &stale),
           !stale, url.standardizedFileURL.path == path {
            let access = ArchiveDirectoryAccess(url)
            if directoryID(url, path: path) == entry.inode, access.matches(source),
               entry.volumeID == nil || entry.volumeID == (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) {
                return access
            }
        }
        remove(path)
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
    private(set) var submittedToPanel = false
    @Published var notice: String?

    let queue: ArchiveQueue
    private var preferences = ArchivePreferences()
    private var sourceDirectory: URL?
    private let grants: ArchiveFolderGrants
    private var session: [String: ArchiveDirectoryAccess] = [:]
    private var grantChanges: AnyCancellable?
    typealias FolderPicker = (_ folder: URL, _ source: Bool, _ canRemember: Bool) -> (url: URL, remember: Bool)?
    private let folderPicker: FolderPicker?
    @Published private(set) var choosingOutput = false

    init(queue: ArchiveQueue? = nil, browser: ArchiveBrowser? = nil, grants: ArchiveFolderGrants? = nil,
         folderPicker: FolderPicker? = nil) {
        let grants = grants ?? ArchiveFolderGrants.shared
        self.grants = grants
        self.queue = queue ?? ArchiveQueue(grants: grants)
        self.browser = browser ?? ArchiveBrowser()
        self.folderPicker = folderPicker
        grantChanges = grants.invalidated.sink { [weak self] paths in
            for path in paths { self?.session[path] = nil }
        }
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

    func receive(_ input: ArchiveInput) async {
        switch input {
        case .documents(let files, let action): await openFiles(files, mode: action)
        case .finder(let request): await receiveFinderRequest(request)
        }
    }

    private func receiveFinderRequest(_ request: ArchiveRequest) async {
        notice = nil
        reset()
        let dir = request.resolveParent()
        session[dir.standardizedFileURL.path] = ArchiveDirectoryAccess(dir)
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
        case .zip: await start()
        case .here, .extract:
            here = request.action == .here
            if here { location = "source" }
            await start(documentOpen: here ? .here : .folder)
        case .preview, .browseImage: preview()
        case .extractImage: preview(extractWhenReady: true)
        case .mount: preview(.mount)
        case .eject: preview(.eject)
        case .verifyImage: preview(.verify)
        case .test: testArchive()
        case .unpack, .pack, .makeImage, .convert: break
        }
    }

    // 系统“打开方式”只接收本机文件。操作来自本机设置，保存位置来自偏好或用户选择。
    // 访达扩展的单次交接链接仍由 receive 单独校验，不能作为文件或选项传入。
    func openFiles(_ urls: [URL], mode action: ArchiveOpenMode) async {
        notice = nil
        var files = [URL]()
        var seen = Set<String>()
        var reopened = [String: ArchiveDirectoryAccess]()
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
            var status = lstat(url.path, &info)
            if status != 0, errno == EACCES || errno == EPERM {
                let folder = url.deletingLastPathComponent()
                if let access = grants.resolve(folder) {
                    reopened[folder.standardizedFileURL.path] = access
                    status = lstat(url.path, &info)
                }
            }
            guard status == 0, (info.st_mode & S_IFMT) == S_IFREG else {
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
        session = reopened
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
            await start(documentOpen: action)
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
        if !session.isEmpty {
            let parents = Set(urls.map { $0.deletingLastPathComponent().standardizedFileURL.path })
            session = session.filter { parents.contains($0.key) && $0.value.matches($0.value.url) }
        }
        inputs = urls
        sourceDirectory = urls.first?.deletingLastPathComponent()
        if urls.count < 2 { separate = false }
        name = urls.count == 1 ? baseName(urls[0]) : (urls.isEmpty ? "" : "归档")
        clearPasswords()
        if mode == .convert, let first = urls.first {
            setFormat(ArchiveRequest.openSuffix(first)?.hasPrefix(".zip") == true ? .seven : .zip)
        }
        error = ""
        revision = UUID()
    }

    // 由系统拖放准备一份表单。换源会清除旧口令，但保留同一表单的格式与输出选项。
    func acceptDrop(_ plan: ArchiveDropPlan) {
        guard !queue.upgrading else { notice = ArchiveQueue.upgradeMessage; return }
        if mode != plan.mode { reset() }
        mode = plan.mode
        setInputs(plan.urls)
        if mode.browser { preview() }
    }

    // 拖出或快速查看期间持有当前来源的目录令牌，切换表单不会撤销正在进行的操作。
    func accessForExport(_ file: URL) -> ArchiveDirectoryAccess? {
        let parent = file.deletingLastPathComponent()
        return sourceAccess(parent) ?? grants.resolve(parent)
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

    private static func folderPanel(_ url: URL, source: Bool, canRemember: Bool) -> (NSOpenPanel, NSButton) {
        let panel = NSOpenPanel()
        panel.directoryURL = url
        panel.message = source ? "请选择“\(url.lastPathComponent)”以允许读取所选项目及分卷。"
                               : "请选择保存位置，已有文件会保留。"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = !source
        panel.prompt = source ? "确认原目录" : "选择保存位置"
        let remember = NSButton(checkboxWithTitle: "记住原目录，今后允许直接读取和写入", target: nil, action: nil)
        if canRemember {
            if !source { panel.message = "请选择“\(url.lastPathComponent)”或其他保存位置。仅可记住原目录。" }
            remember.state = .off
            remember.sizeToFit()
            panel.accessoryView = remember
            panel.isAccessoryViewDisclosed = true
        }
        // 无程序坞图标的代理应用也要把系统选择器显示在访达前面。
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        return (panel, remember)
    }

    private func confirmSource(_ url: URL) throws -> URL? {
        let token = revision
        let choice: (URL, Bool)?
        if let folderPicker {
            choice = folderPicker(url, true, true)
        } else {
            let (panel, remember) = Self.folderPanel(url, source: true, canRemember: true)
            guard panel.runModal() == .OK, let selected = panel.url else { return nil }
            choice = (selected, remember.state == .on)
        }
        guard let (selected, remember) = choice, token == revision else { return nil }
        return try acceptFolder(selected, for: url, source: true, canRemember: true, remember: remember)
    }

    private func chooseOutput(_ url: URL, canRemember: Bool) async throws -> URL? {
        let token = revision
        let prior = (destination, location)
        choosingOutput = true
        defer { choosingOutput = false }
        let choice: (URL, Bool)?
        if let folderPicker {
            choice = folderPicker(url, false, canRemember)
        } else {
            // 不进入应用级模态循环，菜单栏和其他窗口仍可处理点击。
            let (panel, remember) = Self.folderPanel(url, source: false, canRemember: canRemember)
            guard await panel.begin() == .OK, let selected = panel.url else { return nil }
            choice = (selected, canRemember && remember.state == .on)
        }
        guard let (selected, remember) = choice, token == revision,
              prior == (destination, location) else { return nil }
        try validate()
        return try acceptFolder(selected, for: url, source: false, canRemember: canRemember, remember: remember)
    }

    private func acceptFolder(_ selected: URL, for url: URL, source: Bool, canRemember: Bool, remember: Bool) throws -> URL? {
        let original = selected.standardizedFileURL.path == url.standardizedFileURL.path
        guard selected.isFileURL, !(source || remember) || original else {
            throw SettingsError("请选择原目录“\(url.lastPathComponent)”。更换保存位置时请取消勾选记住原目录。")
        }
        let access = ArchiveDirectoryAccess(selected)
        guard access.matches(selected) else { throw SettingsError("所选目录已失效，请重新选择。") }
        if canRemember && remember {
            do { try grants.remember(selected, for: url) }
            catch { notice = "未能记住此目录。\(error.localizedDescription)" }
        }
        if original && (source || canRemember) { session[url.standardizedFileURL.path] = access }
        return selected
    }

    // 只允许精确命中的父目录。重新选择文件、目录被替换或用户移除授权时不会沿用旧作用域。
    private func sourceAccess(_ source: URL) -> ArchiveDirectoryAccess? {
        let path = source.standardizedFileURL.path
        if let current = session[path], current.matches(source) { return current }
        session[path] = nil
        return nil
    }

    private func authorizeSource(_ source: URL, files: [URL]? = nil, writing: Bool = false) throws -> Bool {
        let fm = FileManager.default
        let files = files ?? inputs
        let sourcePath = source.standardizedFileURL.path
        guard !files.isEmpty, source.isFileURL,
              files.allSatisfy({ $0.isFileURL && $0.deletingLastPathComponent().standardizedFileURL.path == sourcePath })
        else { throw SettingsError("请选择同一目录中的项目。") }
        let multipleParts = (extracting || mode == .convert) && files.contains { $0.pathExtension == "001" }
        func readable() -> Bool {
            files.allSatisfy { url in
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                return fm.isReadableFile(atPath: url.path)
            } && (!multipleParts || fm.isReadableFile(atPath: source.path))
        }
        // 访达交来的目录即便能读到目录属性，也可能没有保存或枚举分卷的权限。
        // 需要整个目录时应持有自己的访问令牌，不能借用其他并发任务的临时授权。
        let readableNow = readable()
        if !writing && !multipleParts && readableNow { return true }
        if sourceAccess(source) == nil || !readableNow || (writing && !fm.isWritableFile(atPath: source.path)) {
            if let grant = grants.resolve(source) { session[sourcePath] = grant }
        }
        if readableNow || readable() { return true }
        guard try confirmSource(source) != nil else { return false }
        guard readable() else {
            throw SettingsError("无法读取所选项目，请检查原目录权限或重新选择文件。")
        }
        return true
    }

    func preview(_ action: ArchiveBrowser.Action = .list, extractWhenReady: Bool = false) {
        guard mode.browser, let file = inputs.first, let source = sourceDirectory else { return }
        do {
            guard try authorizeSource(source) else { return }
            error = ""
            browser.open(file, action: action) { [weak self] in
                if extractWhenReady { Task { await self?.start() } }
            }
        } catch { self.error = error.localizedDescription }
    }

    func testArchive() {
        guard !queue.upgrading else { error = ArchiveQueue.upgradeMessage; return }
        guard inputs.count == 1, let file = inputs.first, ArchiveRequest.openSuffix(file) != nil,
              let source = sourceDirectory else { return }
        do {
            guard try authorizeSource(source) else { return }
            let secret = mode == .preview ? browser.password : password
            let test = ArchiveJob(inputs: [file], destination: source, format: format, level: level,
                                  name: baseName(file), password: secret.isEmpty ? nil : secret,
                                  hideNames: false, extracting: true, here: false, testing: true)
            try queue.enqueue([test], access: sourceAccess(source))
            reset()
            submittedToPanel = false
            submitted = UUID()
        } catch { self.error = error.localizedDescription }
    }

    private func outputFolder(_ source: URL, files: [URL], documentOpen: ArchiveOpenMode?) async throws -> URL? {
        let fm = FileManager.default
        let canRemember = location == "source" && destination == nil
        guard try authorizeSource(source, files: files, writing: canRemember) else { return nil }
        var output = destination ?? source
        if destination == nil, ["desktop", "downloads"].contains(location), let home = getpwuid(getuid())?.pointee.pw_dir {
            output = URL(fileURLWithPath: String(cString: home), isDirectory: true)
                .appendingPathComponent(location == "desktop" ? "Desktop" : "Downloads", isDirectory: true)
        }
        // 目录授权只决定访问权限。同名文件夹模式仍由用户选择本次输出位置。
        let chooseOnOpen = documentOpen == .folder && destination == nil
        if chooseOnOpen || (destination == nil && location == "choose") || !fm.isWritableFile(atPath: output.path) {
            guard let dir = try await chooseOutput(output, canRemember: canRemember) else { return nil }
            guard fm.isWritableFile(atPath: dir.path) else { throw SettingsError("保存位置不可写，请选择其他目录。") }
            output = dir
            if location != "source" || destination != nil { destination = dir }
        }
        return output
    }

    func start() async {
        await start(documentOpen: nil)
    }

    private func start(documentOpen: ArchiveOpenMode?) async {
        guard !choosingOutput else { return }
        guard !queue.upgrading else { error = ArchiveQueue.upgradeMessage; return }
        error = ""
        do {
            try validate()
            // 同时打开多个目录中的压缩包时，按各自的父目录申请授权。全部确认后再入队，
            // 避免用户在后一个目录取消时，前面的压缩包已经被解压。
            let groups = Dictionary(grouping: inputs) { $0.deletingLastPathComponent().path }
            var pending: [(ArchiveJob, ArchiveDirectoryAccess?)] = []
            var seen = Set<String>()
            for file in inputs {
                let parent = file.deletingLastPathComponent()
                guard seen.insert(parent.path).inserted, let files = groups[parent.path] else { continue }
                let source = groups.count == 1 ? sourceDirectory ?? parent : parent
                guard let output = try await outputFolder(source, files: files, documentOpen: documentOpen) else { return }
                let granted = sourceAccess(source)
                pending += makeJobs(for: files, in: output).map { ($0, granted) }
            }
            let floating = mode == .pack || mode == .unpack || mode == .preview
            try queue.enqueueBatch(pending, showProgressPanel: floating)
            reset()
            submittedToPanel = floating
            submitted = UUID()
        } catch { self.error = error.localizedDescription }
    }
}
