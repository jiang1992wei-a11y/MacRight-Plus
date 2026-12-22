import Cocoa
import FinderSync
import OSLog

class FinderSync: FIFinderSync {
    private var refreshTimer: Timer?
    private var monitored: Set<URL> = []
    private static let logger = Logger(subsystem: AppConstants.extensionBundleID, category: "Finder")

    override init() {
        super.init()
        updateMonitoredDirectories()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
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
        DispatchQueue.main.async { [weak self] in self?.updateMonitoredDirectories() }
    }

    private func updateMonitoredDirectories() {
        var urls: Set<URL> = [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Volumes")]
        if let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) {
            urls.formUnion(volumes)
        } else if !monitored.isEmpty {
            return
        }
        guard urls != monitored else { return }
        monitored = urls
        FIFinderSyncController.default().directoryURLs = urls
    }

    private var config = Configuration()
    private var routes = MenuRoutes()
    private let copies = DispatchQueue(label: "com.macright.templateCopies", qos: .userInitiated)

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let menu = NSMenu(title: "")
        do {
            config = try Preferences.shared.menuConfiguration()
        } catch {
            Self.logger.error("无法读取共享配置")
        }

        let onItems = menuKind == .contextualMenuForItems
        let selection = onItems ? FIFinderSyncController.default().selectedItemURLs() ?? [] : []
        let context = MenuContext(selection: selection)
        let selector = onItems ? #selector(runSelection(_:)) : #selector(runContainer(_:))
        func add(_ entry: MenuEntry, to parent: NSMenu) -> NSMenuItem {
            let item = parent.addItem(withTitle: entry.title, action: selector, keyEquivalent: "")
            item.tag = routes.tag(for: entry.id)
            if config.showIcons { item.image = entry.image(config.terminal) }
            return item
        }

        for block in config.menuBlocks(context) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let target: NSMenu
            if block.nested, let group = block.group {
                let parent = add(group, to: menu)
                parent.action = nil
                target = NSMenu(title: group.title)
                parent.submenu = target
            } else { target = menu }
            for child in block.items { _ = add(child, to: target) }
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
        guard let id = routes.id(for: item.tag), let entry = config.entry(id), entry.matches(context),
              config.entry(entry.parent)?.matches(context) != false else {
            Self.reportFailure("菜单已更新", message: "请重新打开右键菜单。")
            return
        }
        if entry.id == "copy" { copyPaths(urls); return }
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
