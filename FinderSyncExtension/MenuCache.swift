import AppKit
import OSLog

// Finder 每次需要独立的 NSMenu；仅保留配置、路由和图像。状态更新和建菜单都在主线程。
final class MenuCache {
    private static let log = Logger(subsystem: AppConstants.extensionBundleID, category: "Menu")
    private let preferences: Preferences
    private let worker = DispatchQueue(label: "com.macright.menu.resources", qos: .userInitiated)
    private var routes = MenuRoutes()
    private(set) var config = Configuration()
    private var stamp: Stamp?
    private var icons: [String: NSImage] = [:]
    private var applications: [String: URL] = [:]
    private var generation = 0
    private var refreshTime: TimeInterval = 0
    private var refreshing = false
    private var refreshPending = false
    private var watcher: DispatchSourceFileSystemObject?
    private(set) var ready = false

    // 配置用原子替换写入。文件号可识别时间戳和大小均相同的连续保存。
    private struct Stamp: Equatable {
        let inode: UInt64
        let seconds: Int
        let nanos: Int
        let size: Int64

        init?(_ url: URL?) {
            guard let url else { return nil }
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            inode = info.st_ino
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            size = info.st_size
        }
    }

    init(preferences: Preferences = .shared) {
        self.preferences = preferences
    }

    deinit { watcher?.cancel() }

    func prime() {
        let started = ProcessInfo.processInfo.systemUptime
        reloadIfNeeded()
        // 触发 AppKit 首次菜单、符号加载。无需等待应用图标或磁盘扫描。
        _ = build(MenuContext(scene: .background), action: nil)
        // 同级文件夹仅出现在选中项目的菜单里。
        if config.showIcons, let folder = config.entry("newFolder"), folder.enabled {
            _ = icon(folder)
        }
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        Self.log.notice("base menu warmed ms=\(elapsed, privacy: .public)")
        // 先完成空白处菜单预热。压缩按钮只有选中项目时才出现，下一轮主队列再缓存图标。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.config.showIcons else { return }
            for item in self.config.entries where item.enabled &&
                (item.archiveAction != nil || item.id == "archiveTools" || item.id == "diskImages") {
                _ = self.icon(item)
            }
        }
    }

    private func observeChanges() {
        guard watcher == nil, let root = preferences.root else { return }
        let fd = open(root.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete], queue: .main)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if let events = self.watcher?.data, !events.intersection([.rename, .delete]).isEmpty {
                self.watcher?.cancel()
                self.watcher = nil
            }
            self.reloadIfNeeded()
        }
        watcher = source
        source.resume()
    }

    private func reloadIfNeeded() {
        observeChanges()
        let current = Stamp(try? preferences.live)
        guard generation == 0 || current != stamp else { return }
        do {
            config = try preferences.menuConfiguration()
            stamp = current
        } catch {
            Self.log.error("无法读取菜单，保留上次有效配置")
            if generation != 0 { return }
        }
        generation += 1
        icons.removeAll(keepingCapacity: true)
        ready = false
        refreshing = false
        refreshPending = false
        refreshApplications()
    }

    // 先发布可用应用，再加载图标。旧任务的结果不能覆盖新配置。
    func refreshApplications() {
        guard generation > 0 else { return }
        guard !refreshing else { refreshPending = true; return }
        let revision = generation
        let snapshot = config
        let entries = snapshot.entries.filter { $0.enabled && !$0.appIDs(snapshot.terminal).isEmpty }
        refreshing = true
        worker.async { [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            var resolved: [String: URL] = [:]
            var checked = Set<String>()
            for entry in entries {
                for id in entry.appIDs(snapshot.terminal) {
                    if checked.insert(id).inserted {
                        resolved[id] = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                    }
                    if resolved[id] != nil { break }
                }
            }
            let urls = resolved
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == revision else { return }
                self.applications = urls
            }
            var loaded: [URL: NSImage] = [:]
            if snapshot.showIcons {
                for entry in entries where entry.iconSymbol == nil && entry.iconPNG == nil {
                    guard let url = entry.appIDs(snapshot.terminal).compactMap({ urls[$0] }).first,
                          loaded[url] == nil else { continue }
                    let icon = NSWorkspace.shared.icon(forFile: url.path).copy() as? NSImage
                    icon?.size = NSSize(width: 16, height: 16)
                    loaded[url] = icon
                }
            }
            let images = loaded
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == revision else { return }
                for entry in entries where entry.iconSymbol == nil && entry.iconPNG == nil {
                    let url = entry.appIDs(snapshot.terminal).compactMap { urls[$0] }.first
                    self.icons[entry.id] = url.flatMap { images[$0] }
                }
                self.refreshing = false
                self.refreshTime = ProcessInfo.processInfo.systemUptime
                if !self.ready {
                    self.ready = true
                    let elapsed = (self.refreshTime - started) * 1000
                    Self.log.notice("menu resources ready ms=\(elapsed, privacy: .public) apps=\(urls.count, privacy: .public)")
                }
                if self.refreshPending {
                    self.refreshPending = false
                    self.refreshApplications()
                }
            }
        }
    }

    private func icon(_ entry: MenuEntry) -> NSImage? {
        if let image = icons[entry.id] { return image }
        // 未完成预热的应用使用系统符号。这里绝不向 Launch Services 查询应用。
        let image = entry.iconPNG.flatMap { NSImage(data: $0) }
            ?? NSImage(systemSymbolName: entry.iconSymbol ?? entry.symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil)
        image?.size = NSSize(width: 16, height: 16)
        icons[entry.id] = image
        return image
    }

    func menu(_ context: MenuContext, action: Selector?) -> NSMenu {
        // 文件事件可能晚于下一次点击，用一次 stat 兜底，不重复反序列化。
        reloadIfNeeded()
        if !refreshing && ProcessInfo.processInfo.systemUptime - refreshTime > 60 {
            refreshApplications()
        }
        return build(context, action: action)
    }

    func entry(for tag: Int) -> MenuEntry? {
        guard let id = routes.id(for: tag), let entry = config.entry(id),
              config.archive.fast || entry.archiveAction != .zip else { return nil }
        return entry
    }

    private func build(_ context: MenuContext, action: Selector?) -> NSMenu {
        let menu = NSMenu(title: "")
        func add(_ entry: MenuEntry, to parent: NSMenu) -> NSMenuItem {
            let item = parent.addItem(withTitle: entry.title, action: action, keyEquivalent: "")
            item.tag = routes.tag(for: entry.id)
            if config.showIcons { item.image = icon(entry) }
            return item
        }
        let blocks = config.menuBlocks(context) { [self] entry in
            let ids = entry.appIDs(config.terminal)
            return ids.isEmpty || ids.contains { applications[$0] != nil }
        }
        for block in blocks {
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
}
