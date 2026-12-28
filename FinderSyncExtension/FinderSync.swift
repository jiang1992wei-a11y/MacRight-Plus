import Cocoa
import FinderSync
import OSLog

class FinderSync: FIFinderSync {
    private var refreshTimer: Timer?
    private static let baseDirectories: Set<URL> = [
        URL(fileURLWithPath: "/", isDirectory: true),
        URL(fileURLWithPath: "/Volumes", isDirectory: true)
    ]
    private var monitored = FinderSync.baseDirectories
    private let started = ProcessInfo.processInfo.systemUptime
    private var firstMenu = true
    private var scanRunning = false
    private var rescan = false
    private lazy var cache = MenuCache()
    private var config: Configuration { cache.config }
    private static let logger = Logger(subsystem: AppConstants.extensionBundleID, category: "Finder")

    override init() {
        super.init()
        FIFinderSyncController.default().directoryURLs = monitored
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        Self.logger.notice("base directories registered ms=\(elapsed, privacy: .public)")
        DispatchQueue.main.async { [weak self] in self?.cache.prime() }
        updateMonitoredDirectories()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification, NSWorkspace.didWakeNotification] {
            center.addObserver(self, selector: #selector(volumesChanged(_:)), name: name, object: nil)
        }

        // 在扩展漏收卷通知时兜底，允许系统合并唤醒。
        let timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            self?.updateMonitoredDirectories()
        }
        timer.tolerance = 60
        refreshTimer = timer
    }

    deinit {
        refreshTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func volumesChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.updateMonitoredDirectories()
            self?.cache.refreshApplications()
        }
    }

    private func updateMonitoredDirectories() {
        guard !scanRunning else { rescan = true; return }
        scanRunning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scanRunning = false
                if let volumes {
                    let urls = Self.baseDirectories.union(volumes)
                    if self.monitored != urls {
                        self.monitored = urls
                        FIFinderSyncController.default().directoryURLs = urls
                    }
                }
                if self.rescan {
                    self.rescan = false
                    self.updateMonitoredDirectories()
                }
            }
        }
    }

    private let copies = DispatchQueue(label: "com.macright.templateCopies", qos: .userInitiated)

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let request = ProcessInfo.processInfo.systemUptime
        let onItems = menuKind == .contextualMenuForItems
        let selection = onItems ? FIFinderSyncController.default().selectedItemURLs() ?? [] : []
        let context = MenuContext(selection: selection)
        let selector = onItems ? #selector(runSelection(_:)) : #selector(runContainer(_:))
        let menu = cache.menu(context, action: selector)
        let elapsed = (ProcessInfo.processInfo.systemUptime - request) * 1000
        if firstMenu || elapsed >= 50 {
            let age = (request - started) * 1000
            let ready = cache.ready
            let first = firstMenu
            let count = menu.numberOfItems
            Self.logger.notice("menu first=\(first, privacy: .public) ready=\(ready, privacy: .public) age_ms=\(age, privacy: .public) build_ms=\(elapsed, privacy: .public) items=\(count, privacy: .public)")
            firstMenu = false
        }
        return menu
    }

    @objc private func runSelection(_ item: NSMenuItem) {
        perform(item, urls: FIFinderSyncController.default().selectedItemURLs() ?? [], onItems: true)
    }

    @objc private func runContainer(_ item: NSMenuItem) {
        perform(item, urls: [FIFinderSyncController.default().targetedURL()].compactMap { $0 })
    }

    private func perform(_ item: NSMenuItem, urls: [URL], onItems: Bool = false) {
        let context = MenuContext(selection: onItems ? urls : [])
        guard let entry = cache.entry(for: item.tag), entry.matches(context),
              config.entry(entry.parent)?.matches(context) != false else {
            Self.reportFailure("菜单已更新", message: "请重新打开右键菜单。")
            return
        }
        if entry.id == "copy" { copyPaths(urls); return }
        if entry.id == "newFolder" {
            guard let directory = context.siblingDirectory else {
                Self.reportFailure("无法新建文件夹", message: "请在同一目录中选择文件或文件夹。")
                return
            }
            do {
                let folder = try FileCreator.createFolder(in: directory)
                if config.selectNewFile { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            } catch {
                Self.reportFailure("新建文件夹失败", message: error.localizedDescription)
            }
            return
        }
        if entry.kind == .application || entry.id == "vscode" || entry.id == "idea" {
            guard !urls.isEmpty, urls.allSatisfy({ $0.isFileURL }), let application = entry.application(config.terminal) else {
                Self.reportFailure("无法打开所选项目", message: "请确认应用和文件仍然可用。")
                return
            }
            var seen = Set<URL>()
            let targets = urls.map { entry.useDirectory && !MenuContext.isFolder($0) ? $0.deletingLastPathComponent() : $0 }
                .filter { seen.insert($0).inserted }
            TerminalLauncher.open(targets, with: application, name: entry.title)
            return
        }
        guard urls.count == 1, let target = urls.first, target.isFileURL else {
            Self.reportFailure("无法确定目标", message: "请在单个项目或窗口空白处右键操作。")
            return
        }

        do {
            let values = try target.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            let dir = values.isDirectory == true && values.isPackage != true ? target : target.deletingLastPathComponent()
            switch entry.id {
            case "terminal": TerminalLauncher.open(at: dir, using: config.terminal)
            case "cmux": CmuxLauncher.open(at: dir)
            case "custom": promptForFile(in: dir, select: config.selectNewFile)
            default:
                let file: URL
                if let id = entry.attachment {
                    let select = config.selectNewFile
                    let access = dir.startAccessingSecurityScopedResource()
                    copies.async {
                        defer { if access { dir.stopAccessingSecurityScopedResource() } }
                        do {
                            let source = try Preferences.shared.attachment(id)
                            let created = try FileCreator.copyTemplate(entry, source: source, in: dir)
                            if select { DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([created]) } }
                        } catch {
                            Self.reportFailure("创建模板文件失败", message: error.localizedDescription)
                        }
                    }
                    return
                } else if let type = FileType(rawValue: entry.id) {
                    file = try FileCreator.createFile(type: type, in: dir)
                } else {
                    throw SettingsError("未找到菜单对应的操作。")
                }
                if config.selectNewFile { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            }
        } catch {
            Self.reportFailure("操作失败", message: error.localizedDescription)
        }
    }

    static func reportFailure(_ title: String, message: String) {
        logger.error("\(title, privacy: .public)")
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "MacRight+ · \(title)"
            alert.informativeText = message
            alert.addButton(withTitle: "好")
            alert.window.level = .floating
            alert.window.orderFrontRegardless()
            alert.runModal()
        }
    }

    private func promptForFile(in directory: URL, select: Bool) {
        DispatchQueue.main.async {
            let prompt = NSAlert()
            prompt.messageText = "新建自定义文件"
            prompt.informativeText = "在“\(directory.lastPathComponent)”中创建空文件。重名时自动添加编号。"
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
            field.placeholderString = "例如 README.md 或 .env"
            field.setAccessibilityLabel("文件名")
            prompt.accessoryView = field
            prompt.addButton(withTitle: "创建")
            prompt.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
            let window = prompt.window
            window.initialFirstResponder = field
            window.level = .floating
            NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])
            window.makeKeyAndOrderFront(nil)
            guard prompt.runModal() == .alertFirstButtonReturn else { return }
            do {
                let file = try FileCreator.createFile(named: field.stringValue, in: directory)
                if select { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            } catch {
                Self.reportFailure("新建文件失败", message: error.localizedDescription)
            }
        }
    }

    private func copyPaths(_ urls: [URL]) {
        guard !urls.isEmpty, urls.allSatisfy({ $0.isFileURL }) else {
            Self.reportFailure("复制失败", message: "无法读取所选路径。")
            return
        }
        let board = NSPasteboard.general
        board.clearContents()
        if !board.setString(urls.map { $0.path }.joined(separator: "\n"), forType: .string) {
            Self.reportFailure("复制失败", message: "无法写入剪贴板，请重试。")
        }
    }
}
