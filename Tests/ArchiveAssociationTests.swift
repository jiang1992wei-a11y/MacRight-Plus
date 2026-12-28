import AppKit
import UniformTypeIdentifiers

// 回归测试决不写入系统文件关联。模拟不同原应用、用户拒绝、无效切换和外部修改。
@MainActor
private final class TestWorkspace: DocumentWorkspace {
    var handlers = [String: DocumentHandler]()
    var rejected: ArchiveDocument?
    var ignored: ArchiveDocument?
    var changes = [ArchiveDocument]()

    func current(_ document: ArchiveDocument) -> DocumentHandler? { handlers[document.id] }
    func change(_ document: ArchiveDocument, to app: DocumentHandler) async throws {
        changes.append(document)
        if rejected == document { throw CocoaError(.userCancelled) }
        if ignored != document { handlers[document.id] = app }
    }
}

@main
@MainActor
struct ArchiveAssociationTests {
    static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as! [String: Any]
        let groups = info["CFBundleDocumentTypes"] as! [[String: Any]]
        precondition(groups.allSatisfy { $0["LSHandlerRank"] as? String == "Alternate" && $0["CFBundleTypeRole"] as? String == "Viewer" })
        let declared = groups.flatMap { $0["LSItemContentTypes"] as! [String] }
        precondition(declared == ArchiveDocument.all.map(\.id) && declared.count == Set(declared).count)
        precondition(!declared.contains(where: { ["public.item","public.data","public.archive"].contains($0) || $0.hasPrefix("dyn.") }))
        let types = info["CFBundleURLTypes"] as! [[String: Any]]
        precondition(types.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains(ArchiveRequest.scheme) == true })
        for ext in ["tar.gz", "tar.bz2", "tar.xz", "tgz", "tbz2", "tbz", "txz", "tar", "zip", "7z", "rar", "gz", "gzip", "bz2", "bz", "xz"] {
            let path = URL(fileURLWithPath: "/tmp/Archive." + ext.uppercased(), isDirectory: false)
            precondition(ArchiveRequest.openSuffix(path) == "." + ext)
        }
        precondition(ArchiveRequest.openSuffix(URL(fileURLWithPath: "/tmp/example.001")) == nil)
        precondition(ArchiveRequest.suffix(of: "example.gz") == nil)
        print("PASS: host document declarations, compound and single streams, private Finder scheme and limited association scope")

        let suite = "com.macright.tests.associations." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fake = TestWorkspace()
        func app(_ id: String) -> DocumentHandler {
            DocumentHandler(bundleID: "test." + id, url: URL(fileURLWithPath: "/Applications/\(id).app"))
        }
        let mine = app("MacRight"), external = app("Other")
        let zip = ArchiveDocument.archives[0], rar = ArchiveDocument.archives[2]
        for item in ArchiveDocument.all { fake.handlers[item.id] = app(item.title) }
        let before = fake.handlers
        func instance() -> ArchiveAssociations {
            ArchiveAssociations(defaults: defaults, workspace: fake, own: mine)
        }
        let first = instance()
        first.refresh()
        precondition(first.restorable.isEmpty && fake.changes.isEmpty)
        await first.apply(ArchiveDocument.archives, associate: true)
        precondition(first.restorable.count == 10 && first.failures.isEmpty)
        precondition(ArchiveDocument.images.allSatisfy { fake.current($0) == before[$0.id] })
        await first.apply(ArchiveDocument.archives, associate: true)
        precondition(fake.changes.count == 10 && first.previous[rar.id] == before[rar.id])
        let second = instance()
        second.refresh()
        fake.handlers[zip.id] = external
        await second.apply(second.restorable, associate: false)
        precondition(fake.current(zip) == external && second.restorable.isEmpty)
        precondition(ArchiveDocument.all.dropFirst().allSatisfy { fake.current($0) == before[$0.id] })
        await second.apply([zip], associate: true)
        precondition(second.previous[zip.id] == external)
        fake.rejected = zip
        await second.apply([zip], associate: false)
        precondition(second.result.contains("已停止") && fake.current(zip) == mine && second.previous[zip.id] == external)
        fake.rejected = nil
        await second.apply([zip], associate: false)
        precondition(second.failures.isEmpty && fake.current(zip) == external)
        fake.rejected = zip
        await second.apply([zip, rar], associate: true)
        precondition(fake.current(zip) == external && fake.current(rar) == before[rar.id])
        fake.rejected = nil
        fake.ignored = zip
        await second.apply([zip], associate: true)
        precondition(second.pending[zip.id] == true && !second.handles(zip) && second.previous[zip.id] == external)
        let delayed = instance()
        fake.handlers[zip.id] = nil
        delayed.refresh()
        precondition(delayed.pending[zip.id] == true && delayed.previous[zip.id] == external)
        fake.handlers[zip.id] = mine
        delayed.refresh()
        precondition(delayed.restorable == [zip] && delayed.pending.isEmpty)
        await delayed.apply([zip], associate: false)
        precondition(delayed.pending[zip.id] == false && delayed.previous[zip.id] == external)
        fake.handlers[zip.id] = external
        delayed.refresh()
        precondition(delayed.pending.isEmpty && delayed.previous[zip.id] == nil)
        print("PASS: delayed association and restore, transient nil and relaunch retain previous app")
        print("PASS: per-type restore across launches, unchanged images, external overrides, cancelled and unconfirmed handler changes")
    }
}
