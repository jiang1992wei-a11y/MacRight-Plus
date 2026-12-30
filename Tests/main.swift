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

let v6EntryIDs = Set(MenuEntry.additionalEntries.map(\.id))

func folderMigrationTests() throws {
    let base = root.appendingPathComponent("v2-menu")
    try manager.createDirectory(at: base, withIntermediateDirectories: true)
    let prefs = Preferences(root: base)
    var legacy = Configuration()
    legacy.schemaVersion = 2
    legacy.entries.removeAll { $0.id == "newFolder" || $0.id == "archives" || $0.archiveAction != nil || v6EntryIDs.contains($0.id) }
    legacy.put(MenuEntry(id: "txt", title: "我的文本", parent: "files", enabled: false))
    legacy.put(MenuEntry(kind: .group, title: MenuEntry.newFolder.title))
    legacy.moveMenu(["tools"], into: "", before: "copy")
    let data = try PropertyListEncoder().encode(legacy)
    try data.write(to: prefs.live)
    let migrated = try prefs.menuConfiguration()
    require(migrated.schemaVersion == Configuration.version && migrated.entry("newFolder")?.title == "新建同级文件夹 2")
    require(migrated.entries.filter { $0.id != "newFolder" && $0.id != "archives" && $0.archiveAction == nil && !v6EntryIDs.contains($0.id) } == legacy.entries)
    require(migrated.children("archives").count == 8)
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
    print("PASS: v2 menu upgrade, custom name conflicts, original settings preserved, required commands")
}
try folderMigrationTests()

func archiveMenuTests() throws {
    let base = root.appendingPathComponent("v3-menu")
    try manager.createDirectory(at: base, withIntermediateDirectories: true)
    let prefs = Preferences(root: base)
    var legacy = Configuration()
    legacy.schemaVersion = 3
    legacy.entries.removeAll { $0.id == "archives" || $0.archiveAction != nil || v6EntryIDs.contains($0.id) }
    legacy.put(MenuEntry(kind: .group, title: "压缩与解压"))
    legacy.put(MenuEntry(id: "newFolder", title: "压缩选项…", enabled: false))
    legacy.moveMenu(["tools"], into: "", before: "copy")
    let data = try PropertyListEncoder().encode(legacy)
    try data.write(to: prefs.live)
    var config = try prefs.menuConfiguration()
    require(config.schemaVersion == Configuration.version && config.entry("archives")?.title == "压缩与解压 2")
    require(config.entry("archive.pack")?.title == "压缩选项… 2")
    require(config.entries.filter { $0.id != "archives" && $0.archiveAction == nil && !v6EntryIDs.contains($0.id) } == legacy.entries)
    try require(prefs.startup().0 == config && Data(contentsOf: prefs.live) == data)
    let migrated = config
    func actions(_ context: MenuContext) -> [ArchiveAction] {
        config.menuBlocks(context, installed: { _ in true }).flatMap { $0.items.compactMap(\.archiveAction) }
    }
    let pack: [ArchiveAction] = [.zip, .pack, .encrypt]
    let unpack: [ArchiveAction] = [.extract, .here, .unpack, .pack, .preview, .convert, .test]
    let sample = base.appendingPathComponent("合同.7Z")
    let fake = base.appendingPathComponent("文件夹.zip", isDirectory: true)
    try marker.write(to: sample)
    try manager.createDirectory(at: fake, withIntermediateDirectories: false)
    require(actions(MenuContext(selection: [sample])) == unpack)
    require(actions(MenuContext(selection: [fake])) == pack + [.makeImage])
    require(actions(MenuContext(selection: [sample, fake])) == pack + [.separate, .makeImage])
    require(actions(MenuContext(selection: [sample, original])).isEmpty)
    require(actions(MenuContext(selection: [])).isEmpty)
    require(actions(MenuContext(scene: .background)).isEmpty)
    for suffix in ["zip", "7Z", "RAR", "tar", "tar.gz", "TAR.xZ", "tar.bz2", "tgz", "txz", "tbz2", "zip.001", "7Z.001"] {
        require(actions(MenuContext(scene: .file, filenames: ["示例." + suffix])) == unpack)
    }
    for name in ["目录.zip.bak", "资料.md", "A.7z.002", "b.zip.010", "c.001"] {
        require(actions(MenuContext(scene: .file, filenames: [name])) == pack + [.makeImage])
    }
    for name in ["映像.dmg", "image.iso", "光盘.ISO", "安装.dMg"] {
        require(actions(MenuContext(scene: .file, filenames: [name])) == pack + [.mount, .browseImage, .extractImage, .verifyImage, .eject])
    }
    var command = config.entry("archive.encrypt")!
    command.visibleIn = [.folder]
    config.put(command)
    require(actions(MenuContext(scene: .file)) == [.zip, .pack, .makeImage])
    require(actions(MenuContext(scene: .folder)) == pack + [.makeImage])
    var group = config.entry("archives")!
    group.enabled = false
    config.put(group)
    require(actions(MenuContext(selection: [sample])) == [.preview, .convert, .test])
    try prefs.save(config, replacing: migrated)
    try require(prefs.startup().0 == config && prefs.menuConfiguration() == config)
    let preserved = try manager.contentsOfDirectory(at: prefs.path("Preserved"), includingPropertiesForKeys: nil)
    try require(preserved.count == 1 && Data(contentsOf: preserved[0]) == data)
    config.entries.removeAll { $0.id == "archive.zip" }
    mustFail { _ = try Configuration.decode(PropertyListEncoder().encode(config)) }
    print("PASS: archive menus, file types, single and multi-selection, v3 migration and preservation")
}
try archiveMenuTests()

func batchMenuTests() throws {
    let base = root.appendingPathComponent("v4-menu", isDirectory: true)
    try manager.createDirectory(at: base, withIntermediateDirectories: false)
    let prefs = Preferences(root: base)
    var legacy = Configuration()
    legacy.schemaVersion = 4
    legacy.entries.removeAll { $0.archiveAction == .separate || v6EntryIDs.contains($0.id) }
    legacy.selectNewFile = false
    legacy.remove(legacy.entry("archives")!)
    legacy.put(MenuEntry(kind: .group, title: "分别压缩每个项目…"))
    var plist = try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(legacy),
                                                           format: nil) as! [String: Any]
    plist.removeValue(forKey: "archive")
    let bytes = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    try bytes.write(to: prefs.live)
    let migrated = try prefs.menuConfiguration()
    require(migrated.archive == ArchivePreferences(selectResults: false))
    require(migrated.entry("archives") == nil && migrated.entry("archive.separate")?.parent == "")
    require(migrated.entry("archive.separate")?.title == "分别压缩每个项目… 2")
    require(migrated.entries.filter { $0.archiveAction != .separate && !v6EntryIDs.contains($0.id) } == legacy.entries)
    try require(prefs.startup().0 == migrated && Data(contentsOf: prefs.live) == bytes)

    var config = migrated
    config.archive = ArchivePreferences(format: "7Z", level: 9, location: "choose", here: true,
        smart: false, clean: false, fast: true, selectResults: true, notify: true, limit: 3)
    func commands(_ context: MenuContext) -> [MenuEntry] {
        config.menuBlocks(context, installed: { _ in true }).flatMap(\.items).filter { $0.archiveAction != nil }
    }
    let first = base.appendingPathComponent("示例.ZIP.001")
    let second = base.appendingPathComponent("工程.tar.gz")
    let extra = base.appendingPathComponent("示例.ZIP.002")
    for url in [first, second, extra] { try marker.write(to: url) }
    require(ArchiveRequest.suffix(first) == ".zip.001" && ArchiveRequest.suffix(of: "示例.7Z.001") == ".7z.001")
    let selection = MenuContext(selection: [first, second])
    let preview = MenuContext(scene: .files, filenames: [first.lastPathComponent, second.lastPathComponent])
    require(commands(selection) == commands(preview))
    require(commands(selection).compactMap(\.archiveAction) == [.extract, .here, .unpack, .pack])
    require(commands(selection).first?.title == "分别解压到同名文件夹")
    let mixed = MenuContext(selection: [first, extra])
    require(commands(mixed).compactMap(\.archiveAction) == [.zip, .pack, .encrypt, .separate, .makeImage])
    require(commands(mixed).first?.title == "合并压缩为 7Z")
    require(commands(MenuContext(scene: .folder)).first?.title == "快速压缩为 7Z")
    require(commands(MenuContext(selection: [first, original])).isEmpty)
    config.put(MenuEntry(kind: .group, title: "合并压缩为 7Z"))
    require(commands(mixed).first?.title == "合并压缩为 7Z 2")
    config.archive.fast = false
    require(!commands(mixed).contains { $0.archiveAction == .zip })
    config.archive.fast = true
    config.put(MenuEntry(id: "archive.zip", title: "我的压缩命令"))
    require(commands(mixed).first?.title == "我的压缩命令")

    try prefs.save(config, replacing: migrated)
    try require(prefs.startup().0 == config)
    let originals = try manager.contentsOfDirectory(at: prefs.path("Preserved"), includingPropertiesForKeys: nil)
    try require(originals.count == 1 && Data(contentsOf: originals[0]) == bytes)
    let package = base.appendingPathComponent("preferences.macright")
    try prefs.exportPackage(config, to: package)
    let restored = Preferences(root: base.appendingPathComponent("import"))
    try require(restored.importPackage(from: package, previous: Configuration()) == config)
    for invalid in [ArchivePreferences(format: "RAR"), ArchivePreferences(level: 7),
                    ArchivePreferences(location: "/private"), ArchivePreferences(limit: 0), ArchivePreferences(limit: 4)] {
        var broken = config
        broken.archive = invalid
        mustFail { _ = try Configuration.decode(PropertyListEncoder().encode(broken)) }
    }
    config.entries.removeAll { $0.archiveAction == .separate }
    mustFail { _ = try Configuration.decode(PropertyListEncoder().encode(config)) }
    print("PASS: v4 upgrade, batch and split-volume menus, archive preferences validation and backup")
}
try batchMenuTests()

func archiveToolMenuTests() throws {
    let base = root.appendingPathComponent("v5-menu", isDirectory: true)
    try manager.createDirectory(at: base, withIntermediateDirectories: false)
    let prefs = Preferences(root: base)
    var old = Configuration()
    old.schemaVersion = 5
    old.entries.removeAll { v6EntryIDs.contains($0.id) }
    old.remove(old.entry("archives")!)
    old.put(MenuEntry(kind: .group, title: "压缩包工具"))
    old.put(MenuEntry(id: "archive.pack", title: "创建磁盘映像…"))
    old.archive = ArchivePreferences(format: "7Z", level: 9, smart: false, fast: false, limit: 1)
    let data = try PropertyListEncoder().encode(old)
    try data.write(to: prefs.live)
    let config = try prefs.menuConfiguration()
    require(config.archive == old.archive && config.entries.filter { !v6EntryIDs.contains($0.id) } == old.entries)
    require(config.entry("archiveTools")?.title == "压缩包工具 2")
    require(config.entry("archive.makeImage")?.title == "创建磁盘映像… 2")
    require(config.entry("archive.makeImage")?.parent == "" && config.entry("archives") == nil)
    try require(prefs.startup().0 == config && Data(contentsOf: prefs.live) == data)
    let cache = MenuCache(preferences: prefs)
    func menu(_ selection: [URL]) -> NSMenu { cache.menu(MenuContext(selection: selection), action: nil) }
    let image = base.appendingPathComponent("样例.ISO", isDirectory: false)
    let archive = base.appendingPathComponent("示例.zip.001", isDirectory: false)
    let fake = base.appendingPathComponent("目录.dmg", isDirectory: true)
    try marker.write(to: image)
    try marker.write(to: archive)
    try manager.createDirectory(at: fake, withIntermediateDirectories: false)
    require(ArchiveRequest.imageSuffix(image) == ".iso" && ArchiveRequest.isImage(image))
    require(!ArchiveRequest.isArchive(image) && !ArchiveRequest.isImage(fake) && !ArchiveRequest.isImage(archive))
    require(!ArchiveRequest.isImage(base.appendingPathComponent("image.dmg.bak")))
    let diskMenu = menu([image])
    let archiveMenu = menu([archive])
    let tools = archiveMenu.item(withTitle: "压缩包工具 2")?.submenu
    let disk = diskMenu.item(withTitle: "磁盘映像")?.submenu
    require(tools?.items.compactMap { cache.entry(for: $0.tag)?.archiveAction } == [.preview, .convert, .test])
    require(disk?.items.compactMap { cache.entry(for: $0.tag)?.archiveAction } == [.mount, .browseImage, .extractImage, .verifyImage, .eject])
    require(diskMenu.item(withTitle: "压缩包工具 2") == nil && archiveMenu.item(withTitle: "磁盘映像") == nil)
    require(menu([fake]).item(withTitle: "磁盘映像") == nil)
    require(menu([image, archive]).item(withTitle: "磁盘映像") == nil)
    require(menu([image, original]).item(withTitle: "创建磁盘映像… 2") == nil)
    require(menu([]).item(withTitle: "压缩包工具 2") == nil && menu([]).item(withTitle: "磁盘映像") == nil)
    let preview = config.menuBlocks(MenuContext(scene: .file, filenames: [archive.lastPathComponent]), installed: { _ in true })
    require(preview.first { $0.id == "archiveTools" }?.items.map(\.title) == tools?.items.map(\.title))
    var changed = config
    var renamed = changed.entry("archive.preview")!
    renamed.title = "内容预览"
    changed.put(renamed)
    try prefs.save(changed, replacing: config)
    let renamedMenu = menu([archive]).item(withTitle: "压缩包工具 2")?.submenu
    require(renamedMenu?.item(withTitle: "内容预览")?.tag == tools?.item(withTitle: "查看压缩包内容…")?.tag)
    let preserved = try manager.contentsOfDirectory(at: prefs.path("Preserved"), includingPropertiesForKeys: nil)
    try require(preserved.count == 1 && Data(contentsOf: preserved[0]) == data)
    let backup = base.appendingPathComponent("tools.macright")
    try prefs.exportPackage(changed, to: backup)
    let dest = Preferences(root: base.appendingPathComponent("reimport"))
    try require(dest.importPackage(from: backup, previous: Configuration()) == changed)
    changed.entries.removeAll { $0.archiveAction == .verifyImage }
    mustFail { _ = try Configuration.decode(PropertyListEncoder().encode(changed)) }
    print("PASS: archive and image menus, preview parity, v5 migration, tag stability and backup")
}
try archiveToolMenuTests()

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
    let multi = ["copy", "newFolder", "archive.zip", "archive.pack", "archive.encrypt", "archive.separate", "archive.makeImage"]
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
    require(config.children("").map(\.id) == ["md","copy","newFolder",group.id,"files","archives","archiveTools","diskImages","tools"])
    var idea = config.entry("idea")!
    idea.visibleIn = [.file, .files, .folder]
    idea.extensions = MenuEntry.suffixes(" *.JAVA, .xml，properties;java  TAR.gz ")
    require(idea.extensions == ["java","properties","tar.gz","xml"])
    idea.iconSymbol = "hammer"
    config.put(idea)
    require(!commands(.background).contains("idea") && commands(.folder).contains("idea"))
    require(commands(.file, ["Demo.JAVA"]).contains("idea"))
    require(!commands(.file, ["Demo.JAVA.bak"]).contains("idea"))
    require(commands(.files, ["a.Java","b.tar.gz"]) == ["copy","newFolder","idea","archive.zip","archive.pack","archive.encrypt","archive.separate","archive.makeImage"])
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

func menuOverviewTests() throws {
    var config = Configuration()
    func overview(_ query: String = "", _ filter: MenuFilter = .all, open: Set<String> = []) -> MenuOverview {
        MenuOverview(config: config, expanded: open, query: query, filter: filter)
    }
    let initial = overview()
    require(initial.sections.map(\.id) == ["copy"] + config.groups.map(\.id))
    require(initial.sections.first?.group == nil && initial.visibleIDs == ["copy", "newFolder"])
    require(initial.total == 32 && initial.enabledCount == initial.total)
    require(initial.sections.flatMap(\.items) == config.orderedMenu.filter { $0.kind != .group })
    require(overview(open: ["files"]).visibleIDs == initial.visibleIDs.union(config.children("files").map(\.id)))
    for type in FileType.allCases {
        require(config.entry(type.rawValue)?.editorSuffix == "." + type.fileExtension)
    }
    require(config.entry("custom")?.editorSuffix == "" && config.entry("newFolder")?.editorSuffix == "")
    require(config.entry("docx")?.editorTitle == "Word 文档")
    require(config.entry("docx")?.title == "新建 Word 文档")
    require(overview(" .DoCx ").visibleIDs == ["docx"])
    require(overview(".txt").visibleIDs == ["txt"])
    require(overview("archive.convert").visibleIDs == ["archive.convert"])
    require(overview("新建文件").visibleIDs == Set(config.children("files").map(\.id)))
    require(overview("同级").sections.map(\.id) == ["copy"])
    require(overview("同级").visibleIDs == ["newFolder"])
    require(overview("没有匹配的项目").sections.isEmpty)

    let empty = MenuEntry(kind: .group, title: "空白分组")
    config.put(empty)
    require(overview().sections.last?.total == 0)
    require(overview("空白分组").sections.first?.expanded == true)
    let template = MenuEntry(kind: .template, title: "新建周报", parent: "files", filename: "本周报告.rtf",
                             attachment: UUID(), extensions: ["tar.gz"])
    let app = MenuEntry(kind: .application, title: "自定义应用", parent: "tools", bundleID: "invalid.not-installed")
    config.put(template)
    config.put(app)
    require(template.editorTitle == template.title && template.editorSuffix == ".rtf")
    require(overview("本周报告").visibleIDs == [template.id])
    require(overview(".TAR.GZ").visibleIDs == [template.id])
    require(overview("NOT-installed", .enabled).visibleIDs == [app.id])
    var text = config.entry("txt")!
    text.title = "新建笔记"
    text.enabled = false
    config.put(text)
    require(text.editorTitle == text.title)
    require(overview("文件", .disabled).visibleIDs == ["txt"])
    var group = config.entry("files")!
    group.enabled = false
    config.put(group)
    let before = config
    let off = overview("", .disabled)
    require(off.sections.map(\.id) == ["files"] && off.sections[0].expanded)
    require(off.sections[0].enabledCount == 0 && off.sections[0].total == config.children("files").count)
    require(off.visibleIDs == Set(config.children("files").map(\.id)))
    require(off.enabledCount + off.visibleIDs.count == off.total)
    require(overview("新建文件", .enabled).sections.isEmpty)
    require(overview().visibleIDs == initial.visibleIDs && config == before)
    group.enabled = true
    config.put(group)
    require(overview("", .disabled).visibleIDs == ["txt"])
    print("PASS: menu overview counts, temporary expansion, status and suffix filters, custom titles and missing apps")

    config.moveMenu(["md", "sh"], into: "", before: "archives")
    config.moveMenu(["idea"], into: "")
    require(overview().sections.filter { $0.group == nil }.map(\.id) == ["copy", "md", "idea"])
    require(overview().visibleIDs == ["copy", "newFolder", "md", "sh", "idea"])
    require(config.entry("md")?.editorTitle == "新建 Markdown 文件")
    config.moveMenu(overview(".md").visibleIDs, into: "tools")
    require(overview().sections.filter { $0.group == nil }.map(\.id) == ["copy", "sh", "idea"])
    require(overview().sections.flatMap(\.items) == config.orderedMenu.filter { $0.kind != .group })
    for group in config.groups { config.remove(group) }
    try config.validate()
    let flat = overview()
    require(flat.sections.count == 1 && flat.visibleIDs.count == flat.total)
    require(flat.sections.first?.items == config.entries)
    config.restoreLayout()
    require(overview().sections.count == initial.sections.count)
    require(overview().visibleIDs == initial.visibleIDs)
    print("PASS: menu overview retains top-level order, independent command runs, moves, deleted groups and restored layout")
}
try menuOverviewTests()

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
    let selected = cache.menu(MenuContext(selection: [original]), action: nil)
    let shortcut = selected.item(withTitle: "新建同级文件夹")
    require(shortcut?.image != nil && cache.entry(for: shortcut?.tag ?? 0)?.id == "newFolder")
    let quick = selected.item(withTitle: "快速压缩为 ZIP")
    require(!cache.ready && quick?.image != nil && cache.entry(for: quick?.tag ?? 0)?.archiveAction == .zip)
    let archive = cache.menu(MenuContext(scene: .file, filenames: ["测试.rar"]), action: nil)
    let extract = archive.item(withTitle: "解压到同名文件夹")
    require(extract?.image != nil && cache.entry(for: extract?.tag ?? 0)?.archiveAction == .extract)
    require(archive.item(withTitle: "快速压缩为 ZIP") == nil && first.item(withTitle: "压缩选项…") == nil)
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
    updated.archive.format = "TAR.GZ"
    updated.put(MenuEntry(id: "txt", title: "配置更新后", parent: "files"))
    updated = try prefs.save(updated, replacing: settings)
    // 不运行事件循环，直接右键，验证原子替换文件的兜底检测。
    let changed = menu().item(withTitle: "文件")?.submenu?.item(withTitle: "配置更新后")
    let withFormat = cache.menu(MenuContext(selection: [original]), action: nil)
    require(withFormat.item(withTitle: "快速压缩为 TAR.GZ")?.tag == quick?.tag)
    require(quick?.title == "快速压缩为 ZIP")
    require(changed?.tag == textItem.tag && changed?.image == nil)
    require(textItem.title == "冷启动文本")
    var latest = updated
    latest.archive.format = "ZIP"
    latest.put(MenuEntry(id: "txt", title: "配置更新后", parent: "files", enabled: false))
    latest = try prefs.save(latest, replacing: updated)
    waitFor { cache.config == latest && cache.ready }
    require(menu().item(withTitle: "文件")?.submenu?.item(withTitle: "配置更新后") == nil)
    require(menu().items.allSatisfy { $0.image == nil })
    let multiple = cache.menu(MenuContext(scene: .files), action: nil)
    require(multiple.items.filter { !$0.isSeparatorItem }.map(\.title) ==
            ["复制完整路径", "新建同级文件夹", "合并压缩为 ZIP", "压缩选项…", "加密压缩…", "分别压缩每个项目…", "创建磁盘映像…"])
    require(multiple.item(withTitle: "新建同级文件夹")?.tag == shortcut?.tag)
    require(multiple.item(withTitle: "合并压缩为 ZIP")?.tag == quick?.tag && multiple.items.allSatisfy { $0.image == nil })
    let archives = cache.menu(MenuContext(scene: .files, filenames: ["A.zip.001", "B.rar"]), action: nil)
    require(archives.item(withTitle: "分别解压到同名文件夹")?.tag == extract?.tag)
    require(archives.item(withTitle: "批量解压选项…") != nil)
    require(archives.item(withTitle: "合并压缩为 ZIP") == nil)
    var hidden = latest
    hidden.archive.fast = false
    try prefs.save(hidden, replacing: latest)
    require(cache.menu(MenuContext(selection: [original]), action: nil).item(withTitle: "快速压缩为 ZIP") == nil)
    require(cache.entry(for: quick?.tag ?? 0) == nil)
    print("PASS: cold menu, prewarm, fresh instances, stable tags, settings watcher, immediate reload and cache invalidation")
}
try menuCacheTests()

// 首次多选不能依赖后台预热、真实包清单或主程序。文件名、目录和混合选区与逐项分类保持一致。
func largeSelectionTests() throws {
    let base = root.appendingPathComponent("大量选择", isDirectory: true)
    let prefs = Preferences(root: base)
    _ = try prefs.startup()
    let many = try (0..<1000).map { number -> URL in
        let file = base.appendingPathComponent("批次 \(number) #.zip", isDirectory: false)
        try Data().write(to: file)
        return file
    }
    let cache = MenuCache(preferences: prefs)
    let start = ProcessInfo.processInfo.systemUptime
    let files = MenuContext(selection: many)
    let cold = cache.menu(files, action: nil)
    let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
    require(files.onlyArchives && files.folderIndices.isEmpty && files.scene == .files)
    require(files.filenames == many.map(\.lastPathComponent) && files.siblingDirectory?.path == base.path)
    require(cold.item(withTitle: "分别解压到同名文件夹") != nil && cold.item(withTitle: "新建同级文件夹") != nil)
    let directory = base.appendingPathComponent("这是目录.zip", isDirectory: true)
    try manager.createDirectory(at: directory, withIntermediateDirectories: false)
    let mixed = MenuContext(selection: many + [URL(fileURLWithPath: directory.path, isDirectory: false)])
    require(mixed.scene == .mixed && !mixed.onlyArchives && mixed.folderIndices == IndexSet(integer: many.count))
    require(MenuContext(selection: many + [original]).siblingDirectory == nil)
    cache.prime()
    let warm = cache.menu(MenuContext(selection: many), action: nil)
    require(warm.items.map(\.title) == cold.items.map(\.title))
    print("PASS: 1000 selected files, cold/warm parity, directory classification and mixed parents (\(ms) ms first build)")
}
try largeSelectionTests()

// Finder Sync 需要直接注册外置卷，主程序须为受监控的根目录提供系统侧边栏符号。
func sidebarIconTest() throws {
    let project = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    let data = try Data(contentsOf: project.appendingPathComponent("MacRight/Info.plist"))
    let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    let icons = plist?["CFBundleIcons"] as? [String: Any]
    require(plist?["LSUIElement"] as? Bool == true, "启动时必须先以无程序坞图标的代理应用接收文件")
    let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
    require(primary?["CFBundleIconFile"] as? String == "AppIcon")
    require(primary?["CFBundleSymbolName"] as? String == "externaldrive")
    require(NSImage(systemSymbolName: "externaldrive", accessibilityDescription: nil) != nil)
    print("PASS: host app icon and system external drive sidebar symbol")
}
try sidebarIconTest()

func archiveRequestTests() throws {
    let store = Preferences(root: root.appendingPathComponent("handoff", isDirectory: true))
    let (link, file) = try ArchiveRequest.stage(action: .encrypt, urls: [original, shell], store: store)
    require(!link.absoluteString.contains(original.lastPathComponent))
    mustFail { _ = try ArchiveRequest.receive(link.appendingPathComponent("bogus"), store: store) }
    let task = try ArchiveRequest.receive(link, store: store)
    require(task.action == .encrypt && task.names == [original.lastPathComponent, shell.lastPathComponent])
    require(task.resolveParent().path == directory.path && !manager.fileExists(atPath: file.path))
    mustFail { _ = try ArchiveRequest.receive(link, store: store) }
    mustFail { _ = try ArchiveRequest.stage(action: .unpack, urls: [original], store: store) }
    mustFail { _ = try ArchiveRequest.stage(action: .pack, urls: [original, root], store: store) }
    mustFail { _ = try ArchiveRequest.stage(action: .separate, urls: [original], store: store) }
    let a = directory.appendingPathComponent("1.7z.001")
    let b = directory.appendingPathComponent("2.TAR.gz")
    for action in [ArchiveAction.extract, .here, .unpack] {
        let staged = try ArchiveRequest.stage(action: action, urls: [a, b], store: store)
        let received = try ArchiveRequest.receive(staged.0, store: store)
        require(received.names == [a.lastPathComponent, b.lastPathComponent] && received.action == action)
        mustFail { _ = try ArchiveRequest.stage(action: action, urls: [a, original], store: store) }
        mustFail { _ = try ArchiveRequest.stage(action: action, urls: [directory.appendingPathComponent("1.7z.002")], store: store) }
    }
    let iso = directory.appendingPathComponent("系统.IsO", isDirectory: false)
    let dmg = directory.appendingPathComponent("资料.DMG", isDirectory: false)
    for action in [ArchiveAction.preview, .test, .convert, .mount, .eject, .browseImage, .verifyImage, .extractImage] {
        let archive = [ArchiveAction.preview, .test, .convert].contains(action)
        for input in archive ? [a, b] : [iso, dmg] {
            let staged = try ArchiveRequest.stage(action: action, urls: [input], store: store)
            let received = try ArchiveRequest.receive(staged.0, store: store)
            require(received.action == action && received.names == [input.lastPathComponent])
            mustFail { _ = try ArchiveRequest.stage(action: action, urls: [input, input], store: store) }
            mustFail { _ = try ArchiveRequest.stage(action: action, urls: [directory.appendingPathComponent(input.lastPathComponent, isDirectory: true)], store: store) }
        }
        mustFail { _ = try ArchiveRequest.stage(action: action, urls: [archive ? iso : a], store: store) }
    }
    let media = try ArchiveRequest.stage(action: .makeImage, urls: [a, original], store: store)
    try require(ArchiveRequest.receive(media.0, store: store).names == [a.lastPathComponent, original.lastPathComponent])
    print("PASS: single-use private Finder handoff, selection checks and replay rejection")
}
try archiveRequestTests()
