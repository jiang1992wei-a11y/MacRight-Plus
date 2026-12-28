import AppKit

enum MenuScene: String, Codable, CaseIterable, Identifiable {
    case background, file, folder, files, folders, mixed
    var id: String { rawValue }
    var label: String {
        switch self {
        case .background: return "文件夹空白处"
        case .file: return "单个文件"
        case .folder: return "单个文件夹"
        case .files: return "多选文件"
        case .folders: return "多选文件夹"
        case .mixed: return "混合多选"
        }
    }
    var multiple: Bool { self == .files || self == .folders || self == .mixed }
    var includesFiles: Bool { self == .file || self == .files || self == .mixed }
}

struct MenuContext {
    var scene: MenuScene
    var filenames: [String] = []
    private(set) var siblingDirectory: URL?
    private(set) var isPreview = true
    private(set) var onlyArchives = false
    private(set) var singleImage = false
    private(set) var folderIndices = IndexSet()

    init(scene: MenuScene, filenames: [String] = []) {
        self.scene = scene
        self.filenames = filenames
        // 真实菜单与预览共用一次后缀判断，菜单阶段不打开压缩包或启动引擎。
        if (scene == .file || scene == .files) && !filenames.isEmpty {
            onlyArchives = filenames.allSatisfy { ArchiveRequest.suffix(of: $0) != nil }
            if scene == .file, filenames.count == 1, !onlyArchives {
                singleImage = ArchiveRequest.imageSuffix(of: filenames[0]) != nil
            }
        }
    }

    init(selection: [URL]) {
        guard let first = selection.first else {
            self.init(scene: .background)
            isPreview = false
            return
        }
        let parent = first.deletingLastPathComponent()
        let directory = parent.path
        var sameParent = parent.isFileURL && directory != "/" && directory != "/Volumes"
        var files = [String]()
        files.reserveCapacity(selection.count)
        var folders = IndexSet()
        // 单次遍历，普通文件只取一次本地路径。包目录仍按文件处理，不靠后缀猜测。
        for (index, url) in selection.enumerated() {
            let path = url.path
            let last = path.lastIndex(of: "/")
            if index > 0 && sameParent {
                sameParent = url.isFileURL && last.map { path[..<$0] == directory } == true
            }
            if Self.isFolder(url, path: path) {
                folders.insert(index)
            } else if let last, !path.hasSuffix("/") {
                files.append(String(path[path.index(after: last)...]))
            } else {
                files.append(url.lastPathComponent)
            }
        }
        let kind: MenuScene
        if selection.count == 1 { kind = files.isEmpty ? .folder : .file }
        else if files.isEmpty { kind = .folders }
        else { kind = files.count == selection.count ? .files : .mixed }
        self.init(scene: kind, filenames: files)
        folderIndices = folders
        isPreview = false
        if sameParent { siblingDirectory = parent }
    }

    static func isFolder(_ url: URL) -> Bool {
        isFolder(url, path: url.path)
    }

    private static func isFolder(_ url: URL, path: String) -> Bool {
        // 大量普通文件不需要逐个询问 Launch Services 的包属性。目录、链接和不确定项沿用原判定。
        if url.isFileURL && !url.hasDirectoryPath {
            var info = stat()
            if lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG { return false }
        }
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else {
            return url.hasDirectoryPath
        }
        return values.isDirectory == true && values.isPackage != true
    }
}

extension MenuEntry {
    var supportedScenes: [MenuScene] {
        if let action = archiveAction {
            switch action {
            case .extract, .here, .unpack: return [.file, .files]
            case .preview, .convert, .test, .mount, .eject, .browseImage, .verifyImage, .extractImage: return [.file]
            case .separate: return [.files, .folders, .mixed]
            case .zip, .pack, .encrypt, .makeImage: return [.file, .folder, .files, .folders, .mixed]
            }
        }
        if id == "newFolder" || id == "archives" { return [.file, .folder, .files, .folders, .mixed] }
        if id == "archiveTools" || id == "diskImages" { return [.file] }
        if id == "copy" || kind == .group || kind == .application || id == "vscode" || id == "idea" {
            return MenuScene.allCases
        }
        return [.background, .file, .folder]
    }

    // 菜单每次点击都会重建，直接在小型场景列表中匹配，避免为每项反复创建集合。
    private var effectiveScenes: [MenuScene] {
        if let visibleIn { return supportedScenes.filter(visibleIn.contains) }
        if id == "copy" || id == "newFolder" || kind == .group || archiveAction != nil {
            return supportedScenes
        }
        return [.background, .file, .folder]
    }

    var scenes: Set<MenuScene> { Set(effectiveScenes) }

    static func suffixes(_ text: String) -> [String] {
        let terms = text.lowercased().split { $0.isWhitespace || ",，;；".contains($0) }
        return Set(terms.map { String($0.drop(while: { $0 == "." || $0 == "*" })) }.filter { !$0.isEmpty }).sorted()
    }

    func matches(_ context: MenuContext) -> Bool {
        guard enabled, effectiveScenes.contains(context.scene) else { return false }
        if id == "newFolder" && !context.isPreview && context.siblingDirectory == nil { return false }
        if let action = archiveAction {
            guard context.isPreview || context.siblingDirectory != nil else { return false }
            switch action {
            case .extract, .here, .unpack:
                guard context.onlyArchives else { return false }
            case .preview, .convert, .test:
                guard context.onlyArchives && context.filenames.count == 1 else { return false }
            case .mount, .eject, .browseImage, .verifyImage, .extractImage:
                guard context.singleImage else { return false }
            case .makeImage:
                guard !context.onlyArchives && !context.singleImage else { return false }
            case .zip, .encrypt, .separate:
                guard !context.onlyArchives else { return false }
            case .pack: break
            }
        }
        guard context.scene.includesFiles, let extensions, !extensions.isEmpty else { return true }
        return !context.filenames.isEmpty && context.filenames.allSatisfy { filename in
            let lower = filename.lowercased()
            return extensions.contains { lower.hasSuffix("." + $0) }
        }
    }

    func appIDs(_ terminal: TerminalApp) -> [String] {
        if kind == .application { return [bundleID] }
        switch id {
        case "terminal": return [terminal.bundleIdentifier]
        case "cmux": return ["com.cmuxterm.app"]
        case "vscode": return ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"]
        case "idea": return ["com.jetbrains.intellij", "com.jetbrains.intellij.ce", "com.jetbrains.intellij-EAP"]
        default: return []
        }
    }

    func application(_ terminal: TerminalApp) -> URL? {
        for id in appIDs(terminal) {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return url }
        }
        return nil
    }

    func available(_ terminal: TerminalApp) -> Bool {
        appIDs(terminal).isEmpty || application(terminal) != nil
    }

    func image(_ terminal: TerminalApp, size: CGFloat = 16) -> NSImage? {
        let result: NSImage?
        if let iconPNG, let custom = NSImage(data: iconPNG) {
            result = custom
        } else if let iconSymbol, let system = NSImage(systemSymbolName: iconSymbol, accessibilityDescription: nil) {
            result = system
        } else if let url = application(terminal) {
            result = NSWorkspace.shared.icon(forFile: url.path).copy() as? NSImage
        } else {
            result = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        result?.size = NSSize(width: size, height: size)
        return result
    }
}

struct MenuBlock: Identifiable {
    let group: MenuEntry?
    var items: [MenuEntry]
    let nested: Bool
    var id: String { group?.id ?? items[0].id }
}

extension Configuration {
    // 仅改变菜单和预览的显示文字；配置中的自定义标题、操作 ID 与 tag 保持不变。
    private func displayEntry(_ entry: MenuEntry, in context: MenuContext) -> MenuEntry {
        guard context.scene.multiple || (entry.id == "archive.zip" && archive.format != "ZIP"),
              let action = entry.archiveAction, entry.title == MenuEntry.archiveTitles[action] else { return entry }
        var copy = entry
        switch action {
        case .zip:
            copy.title = (context.scene.multiple ? "合并压缩为 " : "快速压缩为 ") + archive.format
        case .extract where context.scene.multiple: copy.title = "分别解压到同名文件夹"
        case .unpack where context.scene.multiple: copy.title = "批量解压选项…"
        default: return entry
        }
        if entries.contains(where: { $0.title == copy.title }) {
            let names = Set(entries.map(\.title))
            let title = copy.title
            var n = 2
            while names.contains(copy.title) {
                copy.title = "\(title) \(n)"
                n += 1
            }
        }
        return copy
    }

    // 预览和 Finder 共享筛选、分隔线和空组处理。多选时简化单一命令。
    func menuBlocks(_ context: MenuContext, installed: ((MenuEntry) -> Bool)? = nil) -> [MenuBlock] {
        let grouped = Dictionary(grouping: entries, by: \.parent)
        func visible(_ entry: MenuEntry) -> MenuEntry? {
            guard entry.matches(context), archive.fast || entry.archiveAction != .zip,
                  installed?(entry) ?? entry.available(terminal) else { return nil }
            return displayEntry(entry, in: context)
        }
        var blocks: [MenuBlock] = []
        for root in grouped[""] ?? [] {
            if root.kind == .group {
                guard root.matches(context) else { continue }
                let children = (grouped[root.id] ?? []).compactMap(visible)
                guard !children.isEmpty else { continue }
                blocks.append(MenuBlock(group: root, items: children, nested: root.submenu && !context.scene.multiple))
            } else if let root = visible(root) {
                if !blocks.isEmpty && blocks.last?.group == nil {
                    blocks[blocks.count - 1].items.append(root)
                } else {
                    blocks.append(MenuBlock(group: nil, items: [root], nested: false))
                }
            }
        }
        return blocks
    }

    var orderedMenu: [MenuEntry] {
        let grouped = Dictionary(grouping: entries, by: \.parent)
        return (grouped[""] ?? []).flatMap { [$0] + (grouped[$0.id] ?? []) }
    }

    // 按屏幕顺序整体移动，分组始终留在一级，子项通过 parent 跟随。
    mutating func moveMenu(_ ids: Set<String>, into parent: String, before anchor: String? = nil) {
        guard parent.isEmpty || entry(parent)?.kind == .group else { return }
        var moving = orderedMenu.filter { ids.contains($0.id) }
        guard !moving.isEmpty, parent.isEmpty || !moving.contains(where: { $0.kind == .group }) else { return }
        if let anchor, ids.contains(anchor) || entry(anchor)?.parent != parent { return }
        for i in moving.indices { moving[i].parent = parent }
        entries.removeAll { ids.contains($0.id) }
        let position = entries.firstIndex { $0.id == anchor } ?? entries.endIndex
        entries.insert(contentsOf: moving, at: position)
    }
}
