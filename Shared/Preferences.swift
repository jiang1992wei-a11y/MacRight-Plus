import Foundation

enum TerminalApp: String, Codable, CaseIterable, Identifiable {
    case terminal = "Terminal"
    case iterm = "iTerm"

    var id: String { rawValue }
    var bundleIdentifier: String {
        self == .terminal ? "com.apple.Terminal" : "com.googlecode.iterm2"
    }
    var displayName: String { self == .terminal ? "Terminal" : "iTerm2" }
}

// 与访达共享的仅是轻量偏好。密码、任务和临时目录授权不写入菜单或备份。
struct ArchivePreferences: Codable, Equatable {
    var format = "ZIP"
    var level = 5
    var location = "source"
    var here = false
    var smart = true
    var clean = true
    var fast = true
    var selectResults = true
    var notify = false
    var limit = 2

    func validate() throws {
        guard ["ZIP", "7Z", "TAR", "TAR.GZ", "TAR.BZ2", "TAR.XZ"].contains(format),
              [0, 1, 5, 9].contains(level),
              ["source", "desktop", "downloads", "choose"].contains(location),
              (1...3).contains(limit) else {
            throw SettingsError("压缩格式、等级、保存位置或并行任务数无效。")
        }
    }
}

struct MenuEntry: Identifiable, Codable, Equatable {
    enum Kind: String, Codable { case command, group, template, application }
    static let newFolder = MenuEntry(id: "newFolder", title: "新建同级文件夹")
    private static let archiveCommands: [(ArchiveAction, String)] = [
        (.extract, "解压到同名文件夹"), (.here, "解压到当前位置"), (.unpack, "解压选项…"),
        (.zip, "快速压缩为 ZIP"), (.pack, "压缩选项…"), (.encrypt, "加密压缩…"),
        (.separate, "分别压缩每个项目…")
    ]
    static let archiveEntries = [MenuEntry(id: "archives", kind: .group, title: "压缩与解压")]
        + archiveCommands.map { MenuEntry(id: "archive." + $0.0.rawValue, title: $0.1, parent: "archives") }
    private static let archiveTools: [(ArchiveAction, String)] = [
        (.preview, "查看压缩包内容…"), (.convert, "转换压缩格式…"), (.test, "测试压缩包完整性")
    ]
    private static let imageTools: [(ArchiveAction, String)] = [
        (.mount, "挂载磁盘映像"), (.browseImage, "浏览磁盘映像…"),
        (.extractImage, "提取到同名文件夹"), (.verifyImage, "验证磁盘映像"),
        (.eject, "推出磁盘映像")
    ]
    private static let createImage: (ArchiveAction, String) = (.makeImage, "创建磁盘映像…")
    static let additionalEntries: [MenuEntry] = {
        var items = [MenuEntry(id: "archive." + createImage.0.rawValue, title: createImage.1, parent: "archives")]
        for (id, title, tools) in [("archiveTools", "压缩包工具", archiveTools), ("diskImages", "磁盘映像", imageTools)] {
            items.append(MenuEntry(id: id, kind: .group, title: title, submenu: true))
            items += tools.map { MenuEntry(id: "archive." + $0.0.rawValue, title: $0.1, parent: id) }
        }
        return items
    }()
    private static let archiveActions: [String: ArchiveAction] = Dictionary(
        uniqueKeysWithValues: (archiveCommands + [createImage] + archiveTools + imageTools)
            .map { ("archive." + $0.0.rawValue, $0.0) }
    )
    static let archiveTitles = Dictionary(uniqueKeysWithValues: archiveCommands)

    var archiveAction: ArchiveAction? { kind == .command ? Self.archiveActions[id] : nil }

    var id = UUID().uuidString
    var kind: Kind = .command
    var title: String
    var parent = ""
    var enabled = true
    var submenu = false
    var filename = ""
    var attachment: UUID?
    var checksum: Data?
    var bundleID = ""
    var useDirectory = false
    // 可选键保留旧配置和历史包的默认行为。
    var visibleIn: [MenuScene]?
    var extensions: [String]?
    var iconSymbol: String?
    var iconPNG: Data?

    var symbol: String {
        switch kind {
        case .group: return submenu ? "folder.fill" : "rectangle.3.group"
        case .application: return "app"
        case .template: return "doc.badge.plus"
        case .command:
            switch id {
            case "copy": return "doc.on.doc"
            case "newFolder": return "folder.badge.plus"
            case "archive.extract": return "folder"
            case "archive.here": return "arrow.down.to.line"
            case "archive.unpack", "archive.pack": return "slider.horizontal.3"
            case "archive.zip": return "archivebox"
            case "archive.separate": return "square.stack.3d.up"
            case "archive.encrypt": return "lock"
            case "archive.preview", "archive.browseImage": return "eye"
            case "archive.convert": return "arrow.left.arrow.right"
            case "archive.test", "archive.verifyImage": return "checkmark.shield"
            case "archive.makeImage": return "externaldrive.badge.plus"
            case "archive.mount": return "externaldrive"
            case "archive.eject": return "eject"
            case "archive.extractImage": return "folder.badge.plus"
            case "terminal", "cmux", "sh": return "terminal"
            case "vscode", "idea": return "chevron.left.forwardslash.chevron.right"
            case "xlsx": return "tablecells"
            case "pptx": return "rectangle.on.rectangle"
            case "json", "yaml": return "curlybraces"
            case "sql": return "cylinder"
            case "custom": return "plus.square"
            default: return "doc.text"
            }
        }
    }

    static func validFilename(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        name != "." && name != ".." && !name.contains("/") && !name.contains(":") &&
        name.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

struct Configuration: Codable, Equatable {
    static let version = 6
    var schemaVersion = version
    var automaticBackup = true
    var backupLimit = 10
    var templates: [MenuEntry] { entries.filter { $0.kind == .template } }

    var terminal: TerminalApp = .terminal
    var selectNewFile = true
    var showIcons = true
    var archive = ArchivePreferences()
    var entries: [MenuEntry] = [
        MenuEntry(id: "copy", title: "复制完整路径"),
        .newFolder,
        MenuEntry(id: "files", kind: .group, title: "新建文件"),
        MenuEntry(id: "txt", title: "新建文本文件", parent: "files"),
        MenuEntry(id: "docx", title: "新建 Word 文档", parent: "files"),
        MenuEntry(id: "xlsx", title: "新建 Excel 表格", parent: "files"),
        MenuEntry(id: "pptx", title: "新建 PowerPoint 演示", parent: "files"),
        MenuEntry(id: "md", title: "新建 Markdown 文件", parent: "files"),
        MenuEntry(id: "sh", title: "新建 Shell 脚本", parent: "files"),
        MenuEntry(id: "sql", title: "新建 SQL 文件", parent: "files"),
        MenuEntry(id: "json", title: "新建 JSON 文件", parent: "files"),
        MenuEntry(id: "yaml", title: "新建 YAML 文件", parent: "files"),
        MenuEntry(id: "custom", title: "新建自定义文件…", parent: "files"),
    ] + MenuEntry.archiveEntries + MenuEntry.additionalEntries + [
        MenuEntry(id: "tools", kind: .group, title: "打开方式"),
        MenuEntry(id: "vscode", title: "使用 VS Code 打开", parent: "tools"),
        MenuEntry(id: "idea", title: "使用 IntelliJ IDEA 打开", parent: "tools"),
        MenuEntry(id: "terminal", title: "在此打开终端", parent: "tools"),
        MenuEntry(id: "cmux", title: "在此处打开 cmux", parent: "tools")
    ]

    var groups: [MenuEntry] { entries.filter { $0.kind == .group } }

    func children(_ parent: String) -> [MenuEntry] {
        entries.filter { $0.parent == parent }
    }

    func entry(_ id: String) -> MenuEntry? { entries.first { $0.id == id } }

    mutating func put(_ item: MenuEntry) {
        if let index = entries.firstIndex(where: { $0.id == item.id }) {
            entries[index] = item
        } else {
            entries.append(item)
        }
    }

    mutating func remove(_ item: MenuEntry) {
        if item.kind == .command { return }
        entries.removeAll { $0.id == item.id }
        for i in entries.indices where entries[i].parent == item.id { entries[i].parent = "" }
    }

    mutating func reorder(_ siblings: [MenuEntry], in parent: String) {
        let positions = entries.indices.filter { entries[$0].parent == parent }
        guard Set(siblings.map(\.id)) == Set(children(parent).map(\.id)),
              positions.count == siblings.count else { return }
        for (index, item) in zip(positions, siblings) { entries[index] = item }
    }

    mutating func restoreLayout() {
        let custom = entries.filter { $0.kind == .template || $0.kind == .application }
        entries = Configuration().entries
        var titles = Set(entries.map(\.title))
        for var item in custom {
            let original = item.title
            var n = 2
            while !titles.insert(item.title).inserted {
                item.title = "\(original) \(n)"
                n += 1
            }
            item.parent = item.kind == .template ? "files" : "tools"
            entries.append(item)
        }
    }

    func validate() throws {
        guard schemaVersion == Self.version, [5, 10, 20, 50].contains(backupLimit) else {
            throw SettingsError("配置版本或备份数量无效。")
        }
        try archive.validate()
        let commands = Set(Configuration().entries.filter { $0.kind == .command }.map(\.id))
        guard Set(entries.filter { $0.kind == .command }.map(\.id)) == commands else {
            throw SettingsError("内置菜单命令缺失或无效。")
        }
        let ids = Set(entries.map(\.id))
        let names = Set(entries.map(\.title))
        let parents = Set(groups.map(\.id))
        guard ids.count == entries.count, names.count == entries.count else {
            throw SettingsError("菜单名称不能重复。")
        }
        for item in entries {
            guard !item.id.isEmpty, (item.kind == .template || item.attachment == nil),
                  (item.kind == .command || !commands.contains(item.id)),
                  (!["tools", "files", "archives", "archiveTools", "diskImages"].contains(item.id) || item.kind == .group) else {
                throw SettingsError("菜单类型与标识不匹配。")
            }
            if let icon = item.iconPNG, icon.count > 65536 || !icon.starts(with: [137,80,78,71,13,10,26,10]) {
                throw SettingsError("菜单图标格式无效或超过 64 KB。")
            }
            if item.scenes.isEmpty { throw SettingsError("请至少选择一个显示场景。") }
            guard !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  item.title.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw SettingsError("请填写有效的菜单名称。")
            }
            guard item.parent.isEmpty || (item.kind != .group && parents.contains(item.parent)) else {
                throw SettingsError("请选择有效分组。")
            }
            if item.kind == .template && (!MenuEntry.validFilename(item.filename) || item.attachment == nil) {
                throw SettingsError("请输入文件名和后缀，不能包含路径、冒号或控制字符。")
            }
            if item.kind == .application && item.bundleID.isEmpty {
                throw SettingsError("请选择一个应用程序。")
            }
        }
    }
}

struct SettingsError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// 两个进程只共享配置文件。模板内容独立存储，构建右键菜单时不会读取大文件。
struct Preferences {
    // 临时签名无法可靠访问 App Group。两个沙盒的 homeDirectoryForCurrentUser 不同。
    static let shared: Preferences = {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return Preferences(root: nil) }
        let root = URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Application Support/MacRight", isDirectory: true)
        return Preferences(root: root)
    }()
    let root: URL?

    func path(_ name: String) throws -> URL {
        guard let root else { throw SettingsError("无法访问 MacRight+ 共享目录，请检查应用和扩展的签名。") }
        return root.appendingPathComponent(name, isDirectory: false)
    }

    func load() throws -> Configuration {
        do {
            let data = try Data(contentsOf: path("Menu-v1.plist"))
            return try Configuration.decode(data)
        } catch CocoaError.fileReadNoSuchFile {
            let old = UserDefaults(suiteName: AppConstants.appGroupID) ?? .standard
            var config = Configuration()
            config.terminal = TerminalApp(rawValue: old.string(forKey: "preferredTerminal") ?? "") ?? .terminal
            for (id, key) in [("docx", "enableDocx"), ("xlsx", "enableXlsx"), ("pptx", "enablePptx")] {
                if var item = config.entry(id), let enabled = old.object(forKey: key) as? Bool {
                    item.enabled = enabled
                    config.put(item)
                }
            }
            return config
        }
    }

    func menuConfiguration() throws -> Configuration {
        do {
            if !FileManager.default.fileExists(atPath: try live.path),
               let data = try? Data(contentsOf: path("LastGood.plist")) {
                return try Configuration.decode(data)
            }
            return try load()
        } catch is SchemaError {
            throw SchemaError.future
        } catch {
            return try Configuration.decode(Data(contentsOf: path("LastGood.plist")))
        }
    }

    func template(_ id: UUID) throws -> Data {
        try Data(contentsOf: path("Template-\(id.uuidString)"), options: .mappedIfSafe)
    }
}

enum SchemaError: LocalizedError {
    case future
    var errorDescription: String? { "此配置由更新版本创建，请升级 MacRight+。原文件已保留。" }
}

extension Configuration {
    // 旧版没有 schemaVersion。仅补入后来新增的命令，原有必需项仍由 validate 检查。
    static func decode(_ data: Data) throws -> Configuration {
        guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              var rows = plist["entries"] as? [[String: Any]] else { throw SettingsError("菜单配置不完整。") }
        let version = plist["schemaVersion"] == nil ? 1 : (plist["schemaVersion"] as? Int ?? 0)
        if version > Self.version { throw SchemaError.future }
        guard version > 0 else { throw SettingsError("无效的配置版本。") }
        plist["schemaVersion"] = Self.version
        let defaults: [String: Any] = ["selectNewFile": true, "showIcons": true, "terminal": "Terminal",
                                       "automaticBackup": true, "backupLimit": 10]
        for (key, value) in defaults where plist[key] == nil { plist[key] = value }
        if version < 5, plist["archive"] == nil {
            let prefs = ArchivePreferences(selectResults: plist["selectNewFile"] as? Bool ?? true)
            let data = try PropertyListEncoder().encode(prefs)
            plist["archive"] = try PropertyListSerialization.propertyList(from: data, format: nil)
        }
        let entryDefaults: [String: Any] = ["parent": "", "enabled": true, "submenu": false,
                                            "filename": "", "bundleID": "", "useDirectory": false]
        for i in rows.indices {
            for (key, value) in entryDefaults where rows[i][key] == nil { rows[i][key] = value }
        }
        plist["entries"] = rows
        let bytes = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        var config = try PropertyListDecoder().decode(Self.self, from: bytes)
        if version < 3, config.entry(MenuEntry.newFolder.id) == nil {
            var folder = MenuEntry.newFolder
            let titles = Set(config.entries.map(\.title))
            var n = 2
            while titles.contains(folder.title) {
                folder.title = "\(MenuEntry.newFolder.title) \(n)"
                n += 1
            }
            let copy = config.entries.firstIndex { $0.id == "copy" && $0.parent.isEmpty }
            config.entries.insert(folder, at: copy.map { $0 + 1 } ?? 0)
        }
        if version < 5 {
            // 固定 ID 保持路由稳定。遇到用户已有的同名菜单时只给新增项编号。
            var names = Set(config.entries.map(\.title))
            let existing = Set(config.entries.map(\.id))
            var added = MenuEntry.archiveEntries.filter {
                !existing.contains($0.id) && (version < 4 || $0.archiveAction == .separate)
            }
            for i in added.indices {
                let name = added[i].title
                var number = 2
                while !names.insert(added[i].title).inserted {
                    added[i].title = "\(name) \(number)"
                    number += 1
                }
            }
            if version == 4, let pack = config.entries.firstIndex(where: { $0.archiveAction == .pack }) {
                // v4 可以删除默认分组或把子项移到其他位置，跟随“压缩选项”的实际层级。
                let parent = config.entries[pack].parent
                for i in added.indices { added[i].parent = parent }
                let anchor = config.entries.lastIndex { $0.parent == parent && $0.archiveAction != nil } ?? pack
                config.entries.insert(contentsOf: added, at: anchor + 1)
            } else {
                let tools = config.entries.firstIndex { $0.id == "tools" } ?? config.entries.endIndex
                config.entries.insert(contentsOf: added, at: tools)
            }
        }
        if version < 6 {
            // 不重建用户已删除的“压缩与解压”分组。创建映像跟随现有的压缩入口。
            let parent = config.entry("archive.pack")?.parent ?? ""
            var names = Set(config.entries.map(\.title))
            let existing = Set(config.entries.map(\.id))
            var added = MenuEntry.additionalEntries.filter { !existing.contains($0.id) }
            for i in added.indices {
                if added[i].archiveAction == .makeImage { added[i].parent = parent }
                let title = added[i].title
                var n = 2
                while !names.insert(added[i].title).inserted {
                    added[i].title = "\(title) \(n)"
                    n += 1
                }
            }
            let tools = config.entries.firstIndex { $0.id == "tools" } ?? config.entries.endIndex
            config.entries.insert(contentsOf: added, at: tools)
        }
        try config.validate()
        return config
    }
}

// Finder 会重新构造 NSMenuItem。用数值 tag 映射持久 ID，进程内不复用已删除的路由。
struct MenuRoutes {
    private var tags: [String: Int] = [:]
    private var ids: [Int: String] = [:]

    mutating func tag(for id: String) -> Int {
        if let tag = tags[id] { return tag }
        let tag = tags.count + 1
        tags[id] = tag
        ids[tag] = id
        return tag
    }

    func id(for tag: Int) -> String? { ids[tag] }
}
