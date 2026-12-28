import Foundation
import CryptoKit

struct Snapshot: Identifiable {
    let id: URL
    let date: Date
}

enum TemplateSource {
    case bytes(Data)
    case file(URL)
}

enum Transfer {
    static let block = 1024 * 1024

    static func regularSize(_ url: URL) throws -> UInt64 {
        let attr = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attr[.type] as? FileAttributeType == .typeRegular, let size = attr[.size] as? NSNumber else {
            throw SettingsError("需要普通文件。")
        }
        return size.uint64Value
    }

    @discardableResult
    static func stream(_ input: FileHandle, size: UInt64, into output: FileHandle? = nil) throws -> Data {
        var hash = SHA256()
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: Int(min(remaining, UInt64(block)))), !chunk.isEmpty else {
                throw SettingsError("文件内容不完整。")
            }
            hash.update(data: chunk)
            try output?.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }
        return Data(hash.finalize())
    }

    static func digest(_ url: URL) throws -> Data {
        let size = try regularSize(url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try stream(file, size: size)
    }

    // 所有暂存文件由本应用生成。排他创建，失败时只清理本次创建的文件。
    static func write(_ url: URL, body: (FileHandle) throws -> Void) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        do {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try body(file)
            try file.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

extension Preferences {
    private var fm: FileManager { .default }
    var live: URL { get throws { try path("Menu-v1.plist") } }
    private var good: URL { get throws { try path("LastGood.plist") } }
    private func directory(_ name: String) throws -> URL {
        let dir = try path(name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    func attachment(_ id: UUID) throws -> URL { try path("Template-\(id.uuidString)") }
    private func copyURL(_ id: UUID) throws -> URL { try path("Vault/\(id.uuidString)") }

    func history() throws -> [Snapshot] {
        let folder = try directory("History")
        return try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.pathExtension == "plist" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
            .map { Snapshot(id: $0, date: try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) }
            .sorted { $0.date > $1.date }
    }

    private func record(_ config: Configuration) throws {
        let file = try directory("History").appendingPathComponent(UUID().uuidString + ".plist")
        try PropertyListEncoder().encode(config).write(to: file, options: .atomic)
    }

    func check(_ config: Configuration) -> [String] {
        config.templates.compactMap { item in
            guard let id = item.attachment, let digest = try? Transfer.digest(attachment(id)),
                  item.checksum == nil || digest == item.checksum else { return item.title }
            return nil
        }
    }

    // 模板 UUID 永不覆盖。历史版本共用独立的只读副本，避免每次排序都复制大文件。
    private func seal(_ config: Configuration, verify: Bool) throws -> Configuration {
        var result = config
        for i in result.entries.indices {
            guard let id = result.entries[i].attachment else { continue }
            let file = try attachment(id)
            let backup = try copyURL(id)
            let expected = result.entries[i].checksum
            guard (try? Transfer.regularSize(file)) != nil else {
                throw SettingsError("模板“\(result.entries[i].title)”缺失，请重新导入或恢复备份。")
            }
            let needsCopy = !fm.fileExists(atPath: backup.path)
            if verify || expected == nil || needsCopy {
                let digest = try Transfer.digest(file)
                guard expected == nil || expected == digest else {
                    throw SettingsError("模板“\(result.entries[i].title)”校验失败。")
                }
                result.entries[i].checksum = digest
                if needsCopy || (try? Transfer.digest(backup)) != digest {
                    let temp = backup.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
                    defer { try? fm.removeItem(at: temp) }
                    try fm.copyItem(at: file, to: temp)
                    guard try Transfer.digest(temp) == digest else { throw SettingsError("模板备份校验失败。") }
                    if needsCopy { try fm.moveItem(at: temp, to: backup) }
                    else { _ = try fm.replaceItemAt(backup, withItemAt: temp) }
                }
            }
        }
        return result
    }

    private func protect(_ file: URL) throws {
        let quarantine = try directory("Preserved").appendingPathComponent(UUID().uuidString + "-" + file.lastPathComponent)
        try fm.copyItem(at: file, to: quarantine)
    }

    private func schema(of data: Data) throws -> Int {
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        return plist?["schemaVersion"] as? Int ?? 1
    }

    private func repair(_ config: Configuration) throws -> Configuration {
        for item in config.templates {
            guard let id = item.attachment, let digest = item.checksum else { continue }
            let file = try attachment(id)
            if (try? Transfer.digest(file)) == digest { continue }
            let backup = try copyURL(id)
            guard (try? Transfer.digest(backup)) == digest else {
                throw SettingsError("模板“\(item.title)”和备份均不可用。请重新导入。")
            }
            if fm.fileExists(atPath: file.path) {
                try protect(file)
                try fm.removeItem(at: file)
            }
            try fm.copyItem(at: backup, to: file)
        }
        return try seal(config, verify: true)
    }

    private func prepare() throws {
        guard let root else { throw SettingsError("找不到配置目录。") }
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try directory("Vault")
    }

    // 只有主程序执行迁移和修复。扩展只读，不与主程序竞争写入。
    func startup() throws -> (Configuration, String?) {
        try prepare()
        let exists = fm.fileExists(atPath: try live.path)
        let archived = try history()
        let hasBackups = fm.fileExists(atPath: try good.path) || !archived.isEmpty
        let config: Configuration
        do {
            if !exists && hasBackups { throw SettingsError("配置缺失。") }
            config = try load()
        } catch is SchemaError {
            throw SchemaError.future
        } catch {
            for source in [try good] + archived.map(\.id) {
                guard let restored = try? restoreCandidate(source) else { continue }
                if exists { try protect(live) }
                try commit(restored)
                return (restored, "已从最近可用的备份恢复设置，原异常配置已保留。")
            }
            throw SettingsError("未找到可用的配置副本，请在配置管理中导入备份或重建默认配置。")
        }
        let issues = check(config)
        let sealed: Configuration
        do { sealed = try repair(config) }
        catch {
            if !issues.isEmpty {
                return (config, "请重新导入或移除以下异常模板：" + issues.joined(separator: "、"))
            }
            throw error
        }
        let old = try? Data(contentsOf: live)
        let oldVersion = try old.map { try schema(of: $0) }
        let bytes: Data
        // v2 至 v4 仅在内存中补入命令和偏好。未编辑设置时保留旧版可读的磁盘配置，方便回滚。
        if let old, let oldVersion, (2..<Configuration.version).contains(oldVersion), sealed == config {
            bytes = old
        } else {
            if let oldVersion, oldVersion < Configuration.version { try protect(live) }
            bytes = try PropertyListEncoder().encode(sealed)
        }
        if old != bytes { try bytes.write(to: live, options: .atomic) }
        if (try? Data(contentsOf: good)) != bytes { try bytes.write(to: good, options: .atomic) }
        cleanup(sealed)
        return (sealed, issues.isEmpty ? nil : "已修复模板：" + issues.joined(separator: "、"))
    }

    private func restoreCandidate(_ url: URL) throws -> Configuration {
        try repair(Configuration.decode(Data(contentsOf: url)))
    }

    private func commit(_ config: Configuration) throws {
        let data = try PropertyListEncoder().encode(config)
        if let old = try? Data(contentsOf: live), let version = try? schema(of: old),
           version < Configuration.version {
            try protect(live)
        }
        try data.write(to: live, options: .atomic)
        // 主文件是提交点。副本写入失败时保留上次的有效副本。
        try? data.write(to: good, options: .atomic)
        cleanup(config)
    }

    @discardableResult
    func save(_ config: Configuration, replacing previous: Configuration,
              payload: (UUID, TemplateSource)? = nil, forceBackup: Bool = false) throws -> Configuration {
        try config.validate()
        try prepare()
        if fm.fileExists(atPath: try live.path), try load() != previous {
            throw SettingsError("磁盘上的配置已更改，请先在配置管理中检查并刷新。")
        }
        var staged: URL?
        defer { if let staged { try? fm.removeItem(at: staged) } }
        if let (id, source) = payload {
            guard config.templates.contains(where: { $0.attachment == id }),
                  !previous.templates.contains(where: { $0.attachment == id }) else {
                throw SettingsError("模板标识无效。")
            }
            let file = try attachment(id)
            switch source {
            case .bytes(let data): try data.write(to: file, options: .withoutOverwriting)
            case .file(let url):
                _ = try Transfer.regularSize(url)
                try fm.copyItem(at: url, to: file)
            }
            staged = file
        }
        let next = try seal(config, verify: false)
        if next != previous && (next.automaticBackup || forceBackup) {
            try record(previous)
        }
        try commit(next)
        staged = nil
        return next
    }

    func restore(_ snapshot: Snapshot, previous: Configuration) throws -> Configuration {
        let next = try restoreCandidate(snapshot.id)
        return try replace(with: next, previous: previous)
    }

    func replace(with next: Configuration, previous: Configuration) throws -> Configuration {
        let restored = try seal(next, verify: true)
        if fm.fileExists(atPath: try live.path) {
            let current: Configuration?
            do { current = try load() }
            catch is SchemaError { throw SchemaError.future }
            catch {
                try protect(live)
                current = nil
            }
            if let current {
                guard current == previous else { throw SettingsError("配置已在其他窗口中更改，请先检查并刷新。") }
                try record(current)
            }
        }
        try commit(restored)
        return restored
    }

    // 一天内不清理旧模板，已展开的 Finder 菜单仍可读取自己的副本。
    func cleanup(_ current: Configuration, now: Date = Date()) {
        guard let root, let snapshots = try? history() else { return }
        var keep = Set(current.entries.compactMap(\.attachment))
        for file in snapshots.dropFirst(current.backupLimit) {
            do { try fm.removeItem(at: file.id) } catch { return }
        }
        for url in snapshots.prefix(current.backupLimit).map(\.id) + [root.appendingPathComponent("LastGood.plist")] {
            guard let old = try? Configuration.decode(Data(contentsOf: url)) else { return }
            keep.formUnion(old.entries.compactMap(\.attachment))
        }
        // 按最后一次失去引用的时间计时。源文件的创建时间可能早于导入时间。
        guard let retired = try? directory("Retired"),
              let files = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil),
              let vault = try? directory("Vault"),
              let copies = try? fm.contentsOfDirectory(at: vault, includingPropertiesForKeys: nil) else { return }
        let originals = files.map(\.lastPathComponent).filter { $0.hasPrefix("Template-") }
        let candidates = Set(originals.compactMap { UUID(uuidString: String($0.dropFirst(9))) })
            .union(copies.compactMap { UUID(uuidString: $0.lastPathComponent) })
        for id in candidates {
            let marker = retired.appendingPathComponent(id.uuidString)
            if keep.contains(id) {
                if fm.fileExists(atPath: marker.path) { try? fm.removeItem(at: marker) }
                continue
            }
            guard let start = try? marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
                try? Data().write(to: marker, options: .withoutOverwriting)
                continue
            }
            guard now.timeIntervalSince(start) >= 86400 else { continue }
            try? fm.removeItem(at: attachment(id))
            try? fm.removeItem(at: copyURL(id))
            try? fm.removeItem(at: marker)
        }
    }
}

// 单文件包使用定长前缀和有界清单。模板按清单顺序逐块传输，导入时不使用外部路径。
extension Preferences {
    private static let magic = Data("MRPK0001".utf8)
    private static let manifestLimit = 16 * 1024 * 1024

    func exportPackage(_ config: Configuration, to destination: URL) throws {
        try config.validate()
        let metadata = try PropertyListEncoder().encode(config)
        guard metadata.count <= Self.manifestLimit else { throw SettingsError("菜单配置过大。") }
        // 在系统为目标卷分配的替换目录中写完，再原子替换用户选择的文件。
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: destination, create: true)
        defer { try? fm.removeItem(at: staging) }
        let file = staging.appendingPathComponent("Export.macright")
        try Transfer.write(file) { out in
            try out.write(contentsOf: Self.magic)
            try out.write(contentsOf: Data(String(format: "%08x", metadata.count).utf8))
            try out.write(contentsOf: Data(SHA256.hash(data: metadata)))
            try out.write(contentsOf: metadata)
            for entry in config.templates {
                guard let id = entry.attachment else { throw SettingsError("模板缺失。") }
                let url = try attachment(id)
                let size = try Transfer.regularSize(url)
                try out.write(contentsOf: Data(String(format: "%016llx", size).utf8))
                let source = try FileHandle(forReadingFrom: url)
                defer { try? source.close() }
                guard try Transfer.stream(source, size: size, into: out) == entry.checksum else {
                    throw SettingsError("模板“\(entry.title)”校验失败，导出已取消。")
                }
            }
        }
        if fm.fileExists(atPath: destination.path) { _ = try fm.replaceItemAt(destination, withItemAt: file) }
        else { try fm.moveItem(at: file, to: destination) }
    }

    func importPackage(from source: URL, previous: Configuration) throws -> Configuration {
        try prepare()
        let length = try Transfer.regularSize(source)
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        let invalid = SettingsError("备份包格式错误、已损坏或版本不受支持。")
        func read(_ count: Int) throws -> Data {
            guard let bytes = try file.read(upToCount: count), bytes.count == count else { throw invalid }
            return bytes
        }
        func number(_ count: Int) throws -> UInt64 {
            guard let value = UInt64(String(decoding: try read(count), as: UTF8.self), radix: 16) else { throw invalid }
            return value
        }
        guard try read(8) == Self.magic else { throw invalid }
        let size = try number(8)
        guard size > 0, size <= Self.manifestLimit else { throw invalid }
        let digest = try read(32)
        let data = try read(Int(size))
        guard digest == Data(SHA256.hash(data: data)) else { throw invalid }
        var config = try Configuration.decode(data)
        var files: [URL] = []
        defer { for file in files { try? fm.removeItem(at: file) } }
        for i in config.entries.indices where config.entries[i].kind == .template {
            let bytes = try number(16)
            let pos = try file.offset()
            guard pos <= length, bytes <= length - pos else { throw invalid }
            let id = UUID()
            let target = try attachment(id)
            try Transfer.write(target) { out in
                guard try Transfer.stream(file, size: bytes, into: out) == config.entries[i].checksum else {
                    throw invalid
                }
            }
            files.append(target)
            config.entries[i].attachment = id
        }
        guard try file.offset() == length else { throw invalid }
        let result = try replace(with: config, previous: previous)
        files.removeAll()
        return result
    }
}
