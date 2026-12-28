import AppKit
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let directory = root.appendingPathComponent("含 空格", isDirectory: true)
let manager = FileManager.default
try manager.createDirectory(at: directory, withIntermediateDirectories: false)

let original = directory.appendingPathComponent(FileType.txt.defaultFileName)
let marker = Data("keep".utf8)
try marker.write(to: original)
let link = directory.appendingPathComponent("未命名文本 2.txt")
try manager.createSymbolicLink(at: link, withDestinationURL: original)

DispatchQueue.concurrentPerform(iterations: 12) { _ in
    do {
        for type in FileType.allCases {
            for _ in 0..<2 {
                try FileCreator.createFile(type: type, in: directory)
            }
        }
    } catch {
        fatalError("Concurrent creation failed: \(error)")
    }
}
let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
let total = FileType.allCases.count * 24
precondition(files.count == total + 2)
let saved = try Data(contentsOf: original)
let linkTarget = try manager.destinationOfSymbolicLink(atPath: link.path)
precondition(saved == marker && linkTarget == original.path)
for type in FileType.allCases {
    let expected = type.needsTemplate ? try Data(contentsOf: root.appendingPathComponent("Templates/blank.\(type.rawValue)")) : type.initialData
    let created = files.filter { $0.pathExtension == type.rawValue && $0.lastPathComponent != original.lastPathComponent && $0.lastPathComponent != link.lastPathComponent }
    precondition(created.count == 24)
    for url in created {
        let actual = try Data(contentsOf: url)
        precondition(actual == expected)
    }
}
print("PASS: \(total) concurrent files, matching contents, original file and symlink preserved")

do {
    try FileCreator.createFile(type: .txt, in: directory.appendingPathComponent("missing"))
    fatalError("Unexpected success in nonexistent directory")
} catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
    print("PASS: missing directory reported")
}
try manager.removeItem(at: root.appendingPathComponent("Templates/blank.docx"))
do {
    try FileCreator.createFile(type: .docx, in: directory)
    fatalError("Unexpected success with missing template")
} catch FileCreator.CreationError.missingTemplate(.docx) {
    print("PASS: missing template reported")
}

for (name, second) in [("README", "README 2"), (".env", ".env 2"),
                       ("测试 文件.tar.gz", "测试 文件.tar 2.gz"), ("hello.swift", "hello 2.swift")] {
    let a = try FileCreator.createFile(named: name, in: directory)
    let b = try FileCreator.createFile(named: name, in: directory)
    precondition(a.lastPathComponent == name && b.lastPathComponent == second)
}
for invalid in ["", "  ", ".", "..", "../escape", "a/b", "/tmp/test", "a:b", "a\nb", "x\0y"] {
    do {
        try FileCreator.createFile(named: invalid, in: directory)
        fatalError("Invalid name accepted")
    } catch FileCreator.CreationError.invalidName {}
}
let shell = directory.appendingPathComponent(FileType.sh.defaultFileName)
let script = try String(contentsOf: shell, encoding: .utf8)
precondition(script.hasPrefix("#!/bin/bash\n") && !manager.isExecutableFile(atPath: shell.path))
let json = try Data(contentsOf: directory.appendingPathComponent(FileType.json.defaultFileName))
let object = try JSONSerialization.jsonObject(with: json) as? [String: Any]
precondition(object?.isEmpty == true)
print("PASS: custom names, invalid paths, shell and JSON contents")

let preferences = Preferences(root: root)
let originalConfig = Configuration()
var settings = originalConfig
settings.showIcons = false
settings.selectNewFile = false
settings.terminal = .iterm
let group = MenuEntry(kind: .group, title: "项目文件", submenu: true)
let sample = UUID()
let template = MenuEntry(kind: .template, title: "新建示例", parent: group.id,
                         filename: "示例.bin", attachment: sample)
let app = MenuEntry(kind: .application, title: "测试应用", parent: group.id,
                    bundleID: "com.apple.TextEdit", useDirectory: true)
settings.put(group)
settings.put(template)
settings.put(app)
settings.reorder([app, template], in: group.id)
var builtin = settings.entry("json")!
builtin.title = "创建数据"
builtin.enabled = false
settings.put(builtin)
let bytes = Data([0, 1, 2, 255])
settings = try preferences.save(settings, replacing: originalConfig, payload: (sample, .bytes(bytes)))
let loaded = try Preferences(root: root).load()
precondition(loaded == settings && loaded.children(group.id).map(\.id) == [app.id, template.id] && loaded.entry(template.id)?.checksum?.count == 32)
let output = try FileCreator.createFile(named: template.filename, data: preferences.template(sample), in: directory)
let outputBytes = try Data(contentsOf: output)
precondition(outputBytes == bytes)
var duplicate = settings
duplicate.put(MenuEntry(kind: .group, title: template.title))
do {
    try preferences.save(duplicate, replacing: settings)
    fatalError("Duplicate menu name accepted")
} catch is SettingsError {}
let unmodified = try preferences.load()
precondition(unmodified == settings)
settings.remove(group)
precondition(settings.entry(template.id)?.parent == "")
settings.restoreLayout()
precondition(settings.entry(template.id)?.parent == "files" && settings.entry(app.id)?.parent == "tools")
precondition(settings.entry("json") == originalConfig.entry("json"))
try preferences.save(settings, replacing: loaded)
let retained = try preferences.template(sample)
precondition(retained == bytes)
let beforeDelete = settings
settings.remove(template)
try preferences.save(settings, replacing: beforeDelete)
let delayed = try preferences.template(sample)
precondition(delayed == bytes)
precondition(manager.fileExists(atPath: output.path))
print("PASS: settings sharing, rename, sort, groups, app targets, binary template, reset and removal")

func require(_ value: @autoclosure () throws -> Bool, _ message: String = #function) rethrows {
    if try !value() { fatalError(message) }
}

func mustFail(_ action: () throws -> Void) {
    do { try action(); fatalError("Unexpected success") } catch {}
}

func siblingFolderTests() throws {
    let parent = root.appendingPathComponent("满屏 列表", isDirectory: true)
    let folder = parent.appendingPathComponent("未命名文件夹", isDirectory: true)
    let file = parent.appendingPathComponent("未命名文件夹 2", isDirectory: false)
    let link = parent.appendingPathComponent("未命名文件夹 3", isDirectory: false)
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    try marker.write(to: file)
    try manager.createSymbolicLink(at: link, withDestinationURL: directory)
    let command = MenuEntry.newFolder
    for urls in [[file], [folder], [link], [file, folder, link]] {
        let context = MenuContext(selection: urls)
        require(command.matches(context) && context.siblingDirectory?.path == parent.path)
    }
    for urls in [[], [file, original], [folder, folder.appendingPathComponent("child")],
                 [URL(fileURLWithPath: "/")], [URL(fileURLWithPath: "/Volumes/Drive", isDirectory: true)],
                 [URL(string: "https://example.org/item")!]] {
        let context = MenuContext(selection: urls)
        require(!command.matches(context) && context.siblingDirectory == nil)
    }
    DispatchQueue.concurrentPerform(iterations: 12) { _ in
        do {
            let created = try FileCreator.createFolder(in: parent)
            require(created.hasDirectoryPath)
        } catch { fatalError("Concurrent folder creation failed: \(error)") }
    }
    let items = try manager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
    require(items.count == 15)
    for n in 4...15 {
        let created = parent.appendingPathComponent("未命名文件夹 \(n)")
        try require(manager.contentsOfDirectory(atPath: created.path).isEmpty)
    }
    try require(manager.contentsOfDirectory(atPath: folder.path).isEmpty)
    try require(Data(contentsOf: file) == marker)
    try require(manager.destinationOfSymbolicLink(atPath: link.path) == directory.path)
    let missing = parent.appendingPathComponent("missing", isDirectory: true)
    mustFail { _ = try FileCreator.createFolder(in: missing) }
    require(!manager.fileExists(atPath: missing.path))
    print("PASS: same-parent selection, mixed items, volume and search exclusions, concurrent empty folders and collisions")
}
try siblingFolderTests()

func folderMigrationTests() throws {
    let base = root.appendingPathComponent("v2-menu")
    try manager.createDirectory(at: base, withIntermediateDirectories: true)
    let prefs = Preferences(root: base)
    var legacy = Configuration()
    legacy.schemaVersion = 2
    legacy.entries.removeAll { $0.id == "newFolder" }
    legacy.put(MenuEntry(id: "txt", title: "我的文本", parent: "files", enabled: false))
    legacy.put(MenuEntry(kind: .group, title: MenuEntry.newFolder.title))
    legacy.moveMenu(["tools"], into: "", before: "copy")
    let data = try PropertyListEncoder().encode(legacy)
    try data.write(to: prefs.live)
    let migrated = try prefs.menuConfiguration()
    require(migrated.schemaVersion == 3 && migrated.entry("newFolder")?.title == "新建同级文件夹 2")
    require(migrated.entries.filter { $0.id != "newFolder" } == legacy.entries)
    try require(prefs.startup().0 == migrated && Data(contentsOf: prefs.live) == data)
    var edited = migrated
    var command = edited.entry("newFolder")!
    command.enabled = false
    edited.put(command)
    try prefs.save(edited, replacing: migrated)
    try require(prefs.startup().0 == edited && prefs.menuConfiguration() == edited)
    let preserved = try manager.contentsOfDirectory(at: prefs.path("Preserved"), includingPropertiesForKeys: nil)
    try require(preserved.count == 1 && Data(contentsOf: preserved[0]) == data)
    var broken = edited
    broken.entries.removeAll { $0.id == "newFolder" }
    mustFail { _ = try Configuration.decode(PropertyListEncoder().encode(broken)) }
    legacy.entries.removeAll { $0.id == "txt" }
    mustFail { _ = try Configuration.decode(PropertyListEncoder().encode(legacy)) }
    print("PASS: v2 menu upgrade, custom name conflicts, original settings preserved, v3 validation")
}
try folderMigrationTests()

func phaseFour() throws {
    var config = Configuration()
    var cmd = config.entry("txt")!
    var routes = MenuRoutes()
    let tag = routes.tag(for: cmd.id)
    cmd.title = "创建 TXT"
    config.put(cmd)
    config.put(MenuEntry(kind: .application, title: "新建文本文件", bundleID: "com.apple.TextEdit"))
    try config.validate()
    config.restoreLayout()
    try config.validate()
    require(config.entries.last?.title == "新建文本文件 2")
    require(routes.id(for: tag) == "txt" && routes.id(for: 0) == nil)
    require(routes.tag(for: "txt") == tag)
    let testDir = root.appendingPathComponent("migration")
    try manager.createDirectory(at: testDir, withIntermediateDirectories: true)
    let store = Preferences(root: testDir)
    var legacy = try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(config), format: nil) as! [String:Any]
    for key in ["schemaVersion","showIcons","backupLimit","automaticBackup"] { legacy.removeValue(forKey: key) }
    try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0).write(to: store.live)
    var current = try store.startup().0
    require(current == config)
    let id = UUID()
    let data = Data(repeating: 123, count: 4 * Transfer.block + 5)
    let source = testDir.appendingPathComponent("original")
    try data.write(to: source)
    var next = current
    let custom = MenuEntry(kind: .template, title: "大文件", filename: "大文件.bin", attachment: id)
    next.put(custom)
    mustFail { try store.save(next, replacing: current) }
    current = try store.save(next, replacing: current, payload: (id, .file(source)))
    let output = try FileCreator.copyTemplate(current.entry(custom.id)!, source: store.attachment(id), in: directory)
    try require(Data(contentsOf: output) == data)
    try Data("broken".utf8).write(to: store.attachment(id))
    require(store.check(current) == ["大文件"])
    mustFail { _ = try FileCreator.copyTemplate(current.entry(custom.id)!, source: store.attachment(id), in: directory) }
    require(!manager.fileExists(atPath: directory.appendingPathComponent("大文件 2.bin").path))
    try require(store.startup().0 == current)
    try manager.removeItem(at: store.attachment(id))
    try require(store.startup().0 == current && store.template(id) == data)
    let package = testDir.appendingPathComponent("out.macright")
    try store.exportPackage(current, to: package)
    let dest = Preferences(root: root.appendingPathComponent("restored"))
    let imported = try dest.importPackage(from: package, previous: Configuration())
    let newID = imported.entry(custom.id)!.attachment!
    try require(newID != id && dest.template(newID) == data)
    let archive = try Data(contentsOf: package)
    for damaged in [archive.dropLast(), Data("invalid".utf8), archive + Data([0]), archive.dropLast() + Data([0])] {
        try Data(damaged).write(to: package)
        mustFail { _ = try dest.importPackage(from: package, previous: imported) }
        try require(dest.load() == imported)
    }
    try Data("corrupt".utf8).write(to: store.live)
    try require(store.startup().0 == current)
    let active = try Data(contentsOf: store.live)
    var future = try PropertyListSerialization.propertyList(from: active, format: nil) as! [String:Any]
    future["schemaVersion"] = 99
    let unknown = try PropertyListSerialization.data(fromPropertyList: future, format: .binary, options: 0)
    try unknown.write(to: store.live)
    mustFail { _ = try store.startup() }
    try require(Data(contentsOf: store.live) == unknown)
    try active.write(to: store.live)
    for _ in 0..<8 {
        var changed = current
        changed.backupLimit = 5
        changed.showIcons.toggle()
        current = try store.save(changed, replacing: current)
    }
    let history = try store.history()
    require(history.count == 5)
    let restored = try store.restore(history[0], previous: current)
    try require(restored.showIcons != current.showIcons && store.template(id) == data)
    print("PASS: stable routes, conflict reset, migration, version guard, repair, archive, 4 MiB streaming and retention")
}
try phaseFour()

func backupEdgeCases() throws {
    let base = root.appendingPathComponent("delayed")
    let prefs = Preferences(root: base)
    let initial = try prefs.startup().0
    var changed = initial
    changed.automaticBackup = false
    let uuid = UUID()
    let item = MenuEntry(kind: .template, title: "示例", filename: "test.dat", attachment: uuid)
    changed.put(item)
    let saved = try prefs.save(changed, replacing: initial, payload: (uuid, .bytes(Data([9]))))
    try manager.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: prefs.attachment(uuid).path)
    var removed = saved
    removed.remove(item)
    try prefs.save(removed, replacing: saved)
    try require(prefs.history().isEmpty && prefs.template(uuid) == Data([9]))
    mustFail { try prefs.save(initial, replacing: saved) }
    prefs.cleanup(removed, now: Date().addingTimeInterval(86500))
    mustFail { _ = try prefs.template(uuid) }
    var modified = removed
    modified.automaticBackup = true
    try prefs.save(modified, replacing: removed)
    try Data([0]).write(to: prefs.live)
    try require(prefs.menuConfiguration() == modified)
    try Data([0]).write(to: base.appendingPathComponent("LastGood.plist"))
    try require(prefs.startup().0 == removed)
    print("PASS: backup switch, stale writer protection, delayed deletion, recovery from history")
}
try backupEdgeCases()

func phaseFive() throws {
    var config = Configuration()
    let base = config
    func commands(_ scene: MenuScene, _ names: [String] = []) -> [String] {
        config.menuBlocks(MenuContext(scene: scene, filenames: names), installed: { _ in true })
            .flatMap { $0.items.map(\.id) }
    }
    require(commands(.background).count == 15)
    require(!commands(.background).contains("newFolder"))
    require(commands(.file).contains("newFolder") && commands(.folder).contains("newFolder"))
    let multi = ["copy", "newFolder"]
    require(commands(.files, ["a.sql", "b.java"]) == multi)
    require(commands(.folders) == multi && commands(.mixed, ["a.js"]) == multi)
    let group = MenuEntry(kind: .group, title: "开发组", submenu: true)
    config.put(group)
    require(!config.menuBlocks(MenuContext(scene: .file)).contains { $0.id == group.id })
    config.moveMenu(["idea","vscode"], into: group.id)
    require(config.children(group.id).map(\.id) == ["vscode","idea"])
    config.moveMenu(["md"], into: group.id, before: "idea")
    require(config.children(group.id).map(\.id) == ["vscode","md","idea"])
    config.moveMenu(["md"], into: "", before: "copy")
    require(config.children("").first?.id == "md")
    config.moveMenu([group.id], into: "files")
    require(config.entry(group.id)?.parent == "")
    config.moveMenu([group.id], into: "", before: "files")
    require(config.children("").map(\.id) == ["md","copy","newFolder",group.id,"files","tools"])
    var idea = config.entry("idea")!
    idea.visibleIn = [.file, .files, .folder]
    idea.extensions = MenuEntry.suffixes(" *.JAVA, .xml，properties;java  TAR.gz ")
    require(idea.extensions == ["java","properties","tar.gz","xml"])
    idea.iconSymbol = "hammer"
    config.put(idea)
    require(!commands(.background).contains("idea") && commands(.folder).contains("idea"))
    require(commands(.file, ["Demo.JAVA"]).contains("idea"))
    require(!commands(.file, ["Demo.JAVA.bak"]).contains("idea"))
    require(commands(.files, ["a.Java","b.tar.gz"]) == multi + ["idea"])
    require(commands(.files, ["a.java","b.png"]) == multi)
    let visible = config.menuBlocks(MenuContext(scene: .file, filenames: ["a.java"]), installed: { $0.id != "vscode" })
    require(visible.first { $0.id == group.id }?.items.map(\.id) == ["idea"])
    require(visible.first { $0.id == group.id }?.nested == true)
    var restricted = group
    restricted.visibleIn = [.background]
    config.put(restricted)
    require(!commands(.file, ["a.java"]).contains("idea"))
    let dummy = MenuEntry(kind: .application, title: "其他应用", bundleID: "invalid.invalid.macright-test")
    config.put(dummy)
    require(!config.menuBlocks(MenuContext(scene: .background)).flatMap(\.items).contains(dummy))
    let encoded = try PropertyListEncoder().encode(config)
    try require(Configuration.decode(encoded) == config)
    let test = Preferences(root: root.appendingPathComponent("menuTests"))
    var custom = config.entry("md")!
    custom.iconPNG = Data([1,2,3])
    config.put(custom)
    mustFail { try config.validate() }
    let png = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("MacRight/Assets.xcassets/AppIcon.appiconset/icon_32x32.png")
    custom.iconPNG = try Data(contentsOf: png)
    config.put(custom)
    try test.save(config, replacing: base)
    let backup = root.appendingPathComponent("menu.macright")
    try test.exportPackage(config, to: backup)
    let copy = Preferences(root: root.appendingPathComponent("menuImported"))
    try require(copy.importPackage(from: backup, previous: base) == config)
    print("PASS: six preview scenes, multi-file filtering, app visibility, group moves, icon and rule round-trip")
}
try phaseFive()

// 在全新缓存上触发首次菜单，不能依赖主程序运行或资源队列先完成。
func menuCacheTests() throws {
    let folder = root.appendingPathComponent("cold-menu")
    let prefs = Preferences(root: folder)
    let initial = try prefs.startup().0
    var settings = Configuration()
    settings.put(MenuEntry(id: "files", kind: .group, title: "文件", submenu: true))
    settings.put(MenuEntry(id: "txt", title: "冷启动文本", parent: "files"))
    settings.put(MenuEntry(kind: .application, title: "不存在的应用", bundleID: "invalid.macright.absent"))
    settings = try prefs.save(settings, replacing: initial)
    let cache = MenuCache(preferences: prefs)
    func menu() -> NSMenu { cache.menu(MenuContext(scene: .background), action: nil) }
    func waitFor(_ condition: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !condition() && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        require(condition(), "菜单资源或配置监听未就绪")
    }
    let first = menu()
    guard let textItem = first.item(withTitle: "文件")?.submenu?.item(withTitle: "冷启动文本") else {
        fatalError("首次菜单缺少新建文本")
    }
    require(!cache.ready && cache.entry(for: textItem.tag)?.id == "txt")
    let shortcut = cache.menu(MenuContext(selection: [original]), action: nil).item(withTitle: "新建同级文件夹")
    require(shortcut?.image != nil && cache.entry(for: shortcut?.tag ?? 0)?.id == "newFolder")
    cache.prime()
    waitFor { cache.ready }
    let warmed = menu()
    require(first !== warmed)
    require(warmed.item(withTitle: "不存在的应用") == nil)
    require(warmed.item(withTitle: "文件")?.submenu?.item(withTitle: "冷启动文本")?.image != nil)
    let expected = settings.menuBlocks(MenuContext(scene: .background)).flatMap(\.items).map(\.title)
    let actual = warmed.items.filter { !$0.isSeparatorItem }.flatMap { $0.submenu?.items ?? [$0] }.map(\.title)
    require(actual == expected)
    var updated = settings
    updated.showIcons = false
    updated.put(MenuEntry(id: "txt", title: "配置更新后", parent: "files"))
    updated = try prefs.save(updated, replacing: settings)
    // 不运行事件循环，直接右键，验证原子替换文件的兜底检测。
    let changed = menu().item(withTitle: "文件")?.submenu?.item(withTitle: "配置更新后")
    require(changed?.tag == textItem.tag && changed?.image == nil)
    require(textItem.title == "冷启动文本")
    var latest = updated
    latest.put(MenuEntry(id: "txt", title: "配置更新后", parent: "files", enabled: false))
    latest = try prefs.save(latest, replacing: updated)
    waitFor { cache.config == latest && cache.ready }
    require(menu().item(withTitle: "文件")?.submenu?.item(withTitle: "配置更新后") == nil)
    require(menu().items.allSatisfy { $0.image == nil })
    let multiple = cache.menu(MenuContext(scene: .files), action: nil)
    require(multiple.items.map(\.title) == ["复制完整路径", "新建同级文件夹"])
    require(multiple.items.last?.tag == shortcut?.tag && multiple.items.last?.image == nil)
    print("PASS: cold menu, prewarm, fresh instances, stable tags, settings watcher, immediate reload and cache invalidation")
}
try menuCacheTests()

// Finder Sync 需要直接注册外置卷，主程序须为受监控的根目录提供系统侧边栏符号。
func sidebarIconTest() throws {
    let project = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    let data = try Data(contentsOf: project.appendingPathComponent("MacRight/Info.plist"))
    let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    let icons = plist?["CFBundleIcons"] as? [String: Any]
    let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
    require(primary?["CFBundleIconFile"] as? String == "AppIcon")
    require(primary?["CFBundleSymbolName"] as? String == "externaldrive")
    require(NSImage(systemSymbolName: "externaldrive", accessibilityDescription: nil) != nil)
    print("PASS: host app icon and system external drive sidebar symbol")
}
try sidebarIconTest()
