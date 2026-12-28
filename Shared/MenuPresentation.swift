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

    init(scene: MenuScene, filenames: [String] = []) {
        self.scene = scene
        self.filenames = filenames
    }

    init(selection: [URL]) {
        guard let first = selection.first else {
            self.init(scene: .background)
            isPreview = false
            return
        }
        let files = selection.filter { !Self.isFolder($0) }
        let kind: MenuScene
        if selection.count == 1 { kind = files.isEmpty ? .folder : .file }
        else if files.isEmpty { kind = .folders }
        else { kind = files.count == selection.count ? .files : .mixed }
        self.init(scene: kind, filenames: files.map(\.lastPathComponent))
        isPreview = false
        // 只按所选条目的直接父目录判断，不跟随符号链接，也不把卷本身当作普通文件夹。
        let parent = first.deletingLastPathComponent()
        let path = parent.path
        guard parent.isFileURL, path != "/", path != "/Volumes",
              selection.dropFirst().allSatisfy({ $0.isFileURL && $0.deletingLastPathComponent().path == path })
        else { return }
        siblingDirectory = parent
    }

    static func isFolder(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else {
            return url.hasDirectoryPath
        }
        return values.isDirectory == true && values.isPackage != true
    }
}

extension MenuEntry {
    var supportedScenes: [MenuScene] {
        if id == "newFolder" { return MenuScene.allCases.filter { $0 != .background } }
        if id == "copy" || kind == .group || kind == .application || id == "vscode" || id == "idea" {
            return MenuScene.allCases
        }
        return [.background, .file, .folder]
    }

    var scenes: Set<MenuScene> {
        if let visibleIn { return Set(visibleIn).intersection(supportedScenes) }
        return id == "copy" || id == "newFolder" || kind == .group ? Set(supportedScenes) : [.background, .file, .folder]
    }

    static func suffixes(_ text: String) -> [String] {
        let terms = text.lowercased().split { $0.isWhitespace || ",，;；".contains($0) }
        return Set(terms.map { String($0.drop(while: { $0 == "." || $0 == "*" })) }.filter { !$0.isEmpty }).sorted()
    }

    func matches(_ context: MenuContext) -> Bool {
        guard enabled, scenes.contains(context.scene) else { return false }
        if id == "newFolder" && !context.isPreview && context.siblingDirectory == nil { return false }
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
    // 预览和 Finder 共享筛选、分隔线和空组处理。多选时简化单一命令。
    func menuBlocks(_ context: MenuContext, installed: ((MenuEntry) -> Bool)? = nil) -> [MenuBlock] {
        let grouped = Dictionary(grouping: entries, by: \.parent)
        func show(_ entry: MenuEntry) -> Bool {
            entry.matches(context) && (installed?(entry) ?? entry.available(terminal))
        }
        var blocks: [MenuBlock] = []
        for root in grouped[""] ?? [] where root.matches(context) {
            if root.kind == .group {
                let children = (grouped[root.id] ?? []).filter(show)
                guard !children.isEmpty else { continue }
                blocks.append(MenuBlock(group: root, items: children, nested: root.submenu && !context.scene.multiple))
            } else if show(root) {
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
