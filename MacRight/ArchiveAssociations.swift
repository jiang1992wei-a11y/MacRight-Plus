import AppKit
import UniformTypeIdentifiers

// 文件关联属于本机的 Launch Services，不放进访达菜单配置和可导入的备份。
struct ArchiveDocument: Identifiable, Hashable {
    let title: String
    let id: String

    init(_ title: String, _ identifier: String) {
        self.title = title
        self.id = identifier
    }

    static let archives: [ArchiveDocument] = [
        .init("ZIP", "public.zip-archive"),
        .init("7Z", "org.7-zip.7-zip-archive"),
        .init("RAR", "com.rarlab.rar-archive"),
        .init("TAR", "public.tar-archive"),
        .init("TAR.GZ · GZ", "org.gnu.gnu-zip-archive"),
        .init("TGZ", "org.gnu.gnu-zip-tar-archive"),
        .init("TAR.BZ2 · BZ2", "public.bzip2-archive"),
        .init("TBZ2 · TBZ", "public.tar-bzip2-archive"),
        .init("TAR.XZ · XZ", "org.tukaani.xz-archive"),
        .init("TXZ", "org.tukaani.tar-xz-archive")
    ]
    static let images: [ArchiveDocument] = [
        .init("DMG", "com.apple.disk-image-udif"),
        .init("ISO", "public.iso-image")
    ]
    static let all = archives + images
}

struct DocumentHandler: Codable, Equatable {
    let bundleID: String
    let url: URL

    init(bundleID: String, url: URL) {
        self.bundleID = bundleID
        self.url = url
    }

    init?(_ url: URL?) {
        guard let url, let bundleID = Bundle(url: url)?.bundleIdentifier else { return nil }
        self.init(bundleID: bundleID, url: url)
    }

    var name: String {
        if bundleID == "com.apple.archiveutility" { return "归档实用工具" }
        if bundleID == "com.apple.DiskImageMounter" { return "磁盘映像装载器" }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

@MainActor
protocol DocumentWorkspace {
    func current(_ document: ArchiveDocument) -> DocumentHandler?
    func change(_ document: ArchiveDocument, to app: DocumentHandler) async throws
}

private struct SystemDocumentWorkspace: DocumentWorkspace {
    func current(_ document: ArchiveDocument) -> DocumentHandler? {
        guard let type = UTType(document.id), !type.isDynamic else { return nil }
        return DocumentHandler(NSWorkspace.shared.urlForApplication(toOpen: type))
    }

    func change(_ document: ArchiveDocument, to app: DocumentHandler) async throws {
        guard let type = UTType(document.id), !type.isDynamic else { throw SettingsError("系统无法识别此文件类型。") }
        let workspace = NSWorkspace.shared
        // 旧程序可能移到其他目录。路径上的应用身份变化时不能直接用旧路径。
        let url = DocumentHandler(app.url)?.bundleID == app.bundleID ? app.url
            : workspace.urlForApplication(withBundleIdentifier: app.bundleID)
        guard let url, DocumentHandler(url)?.bundleID == app.bundleID else {
            throw SettingsError("找不到原应用 \(app.name)，请在访达的「显示简介」中选取其他应用。")
        }
        try await workspace.setDefaultApplication(at: url, toOpen: type)
    }
}

@MainActor
final class ArchiveAssociations: ObservableObject {
    static let shared = ArchiveAssociations()
    private static let savedKey = "archivePreviousHandlers.v1"
    private static let pendingKey = "archivePendingHandlers.v1"
    private var recheck: Task<Void, Never>?
    private let defaults: UserDefaults
    private let workspace: DocumentWorkspace
    private let own: DocumentHandler
    @Published private(set) var current: [String: DocumentHandler] = [:]
    @Published private(set) var previous: [String: DocumentHandler]
    @Published private(set) var pending: [String: Bool]
    @Published private(set) var operation = ""
    @Published private(set) var result = ""
    @Published private(set) var failures: [String] = []
    @Published private(set) var stopping = false
    var busy: Bool { !operation.isEmpty }

    init(defaults: UserDefaults = .standard, workspace: DocumentWorkspace? = nil, own: DocumentHandler? = nil) {
        self.defaults = defaults
        self.workspace = workspace ?? SystemDocumentWorkspace()
        self.own = own ?? DocumentHandler(bundleID: Bundle.main.bundleIdentifier ?? "com.macright.app", url: Bundle.main.bundleURL)
        previous = defaults.data(forKey: Self.savedKey)
            .flatMap { try? PropertyListDecoder().decode([String: DocumentHandler].self, from: $0) } ?? [:]
        pending = defaults.dictionary(forKey: Self.pendingKey) as? [String: Bool] ?? [:]
    }

    func refresh() {
        guard !busy else { return }
        var map = [String: DocumentHandler]()
        for item in ArchiveDocument.all { map[item.id] = workspace.current(item) }
        current = map
        // 系统回调与查询结果可能不同步。重新激活或重启后仅复核，绝不静默重设用户选择。
        for item in ArchiveDocument.all {
            guard let enable = pending[item.id], let actual = current[item.id] else { continue }
            let old = previous[item.id]?.bundleID
            if enable && actual.bundleID == own.bundleID {
                setPending(nil, item)
            } else if !enable && actual.bundleID == old {
                try? record(nil, for: item)
                setPending(nil, item)
            } else if actual.bundleID != own.bundleID && actual.bundleID != old {
                setPending(nil, item)
            }
        }
    }

    private func setPending(_ value: Bool?, _ item: ArchiveDocument) {
        pending[item.id] = value
        defaults.set(pending, forKey: Self.pendingKey)
    }

    func handles(_ item: ArchiveDocument) -> Bool {
        current[item.id]?.bundleID == own.bundleID
    }

    var restorable: [ArchiveDocument] {
        ArchiveDocument.all.filter { handles($0) && previous[$0.id] != nil }
    }

    func stop() { stopping = true }

    private func record(_ app: DocumentHandler?, for item: ArchiveDocument) throws {
        var updated = previous
        updated[item.id] = app
        defaults.set(try PropertyListEncoder().encode(updated), forKey: Self.savedKey)
        previous = updated
    }

    // 系统可能逐项询问用户。串行等待确认，每项均回读实际处理程序。
    func apply(_ items: [ArchiveDocument], associate: Bool) async {
        guard !busy, !items.isEmpty else { return }
        recheck?.cancel()
        stopping = false
        result = ""
        failures = []
        var changed = 0
        for (index, item) in items.enumerated() {
            if stopping || Task.isCancelled { break }
            operation = (associate ? "正在关联 " : "正在恢复 ") + item.title + "  \(index + 1)/\(items.count)"
            current[item.id] = workspace.current(item)
            guard handles(item) != associate else { continue }
            do {
                let next: DocumentHandler
                if associate {
                    // 在调用系统前记录原应用，即使重启也能恢复。重复关联不能把原件改成自己。
                    if let original = current[item.id] { try record(original, for: item) }
                    next = own
                } else {
                    guard let old = previous[item.id], old.bundleID != own.bundleID else {
                        throw SettingsError("没有保存此类型的原应用，请在访达「显示简介」的「打开方式」中选择。")
                    }
                    next = old
                }
                setPending(associate, item)
                try await workspace.change(item, to: next)
                for _ in 0..<8 {
                    if workspace.current(item)?.bundleID == next.bundleID { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard workspace.current(item)?.bundleID == next.bundleID else { continue }
                if !associate { try record(nil, for: item) }
                setPending(nil, item)
                changed += 1
            } catch {
                let err = error as NSError
                if (err.domain == NSCocoaErrorDomain && err.code == NSUserCancelledError) ||
                    (err.domain == NSOSStatusErrorDomain && err.code == -128) {
                    setPending(nil, item)
                    stopping = true
                    break
                }
                setPending(nil, item)
                if let reason = error as? SettingsError {
                    failures.append(item.title + " · " + reason.localizedDescription)
                } else {
                    failures.append(item.title + " · 系统未确认更改，原应用记录已保留。请刷新后重试。")
                }
            }
            current[item.id] = workspace.current(item)
        }
        result = (stopping ? "已停止，" : "") + (associate ? "已关联" : "已恢复") + " \(changed) 项"
        operation = ""
        stopping = false
        refresh()
        if !pending.isEmpty {
            result = ""
            recheck = Task { [weak self] in
                for seconds in [1, 3, 6] {
                    do { try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000) }
                    catch { return }
                    guard let self, !self.pending.isEmpty else { return }
                    self.refresh()
                }
            }
        }
    }
}
