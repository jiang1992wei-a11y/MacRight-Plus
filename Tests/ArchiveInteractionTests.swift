import AppKit
import UniformTypeIdentifiers

@main @MainActor
struct ArchiveInteractionTests {
    private static func require(_ value: @autoclosure () throws -> Bool, _ message: String = #function) rethrows {
        if try !value() { fatalError(message) }
    }

    private static func until(_ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !ready() {
            guard Date() < deadline else { throw SettingsError("等待异步操作超时。") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    static func main() async throws {
        let tool = URL(fileURLWithPath: CommandLine.arguments[1])
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("MR interaction \(UUID())", isDirectory: true)
        let dir = root.appendingPathComponent("资料.zip", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let text = root.appendingPathComponent("记录 #1.txt")
        let nested = dir.appendingPathComponent("报告.md")
        let second = dir.appendingPathComponent("报告.txt")
        let content = Data("单项预览".utf8)
        try content.write(to: nested)
        try Data([0,1,2,3]).write(to: second)
        try Data([4,5,6]).write(to: text)
        let image = root.appendingPathComponent("资料.ISO")
        try Data().write(to: image)
        let missing = root.appendingPathComponent("missing")
        let link = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: text)
        let pack = try ArchiveDropPlan([dir, text, text])
        require(pack.mode == .pack && pack.urls == [dir,text])
        try require(ArchiveDropPlan([image]).mode == .browseImage)
        try require(ArchiveDropPlan([dir], preferred: .makeImage).mode == .makeImage)
        for bad in [[text, link], [missing], [URL(string: "https://example.org/file.zip")!], [nested, text]] {
            do { _ = try ArchiveDropPlan(bad); fatalError("invalid drop accepted") } catch {}
        }
        let reader = ArchiveDropReader()
        var drop: Result<ArchiveDropPlan, Error>?
        let providers = [text, dir].map { NSItemProvider(object: $0 as NSURL) }
        reader.load(providers, preferred: nil) { drop = $0 }
        try await until { drop != nil }
        let parsed = try drop!.get()
        require(parsed.mode == .pack && parsed.urls.map(\.path) == [text.path, dir.path])
        reader.load(providers, preferred: nil) { _ in fatalError("stale drop applied") }
        reader.cancel()
        print("PASS: multi-item NSItemProvider drop, ordered paths, duplicate filtering, folders and images, stale drop cancelled")

        let job = ArchiveJob(inputs: pack.urls, destination: root, format: .zip, level: .normal, name: "归档",
                             password: nil, hideNames: false, extracting: false, here: false)
        let engine = ArchiveEngine(executable: tool)
        let archive = try engine.run(job) { _ in }[0]
        let other = dir.appendingPathComponent("不同目录.tar.gz")
        try Data().write(to: other)
        let batch = try ArchiveDropPlan([archive,other])
        require(batch.mode == .unpack)
        try require(ArchiveDropPlan([archive], preferred: .convert).mode == .convert)
        try require(ArchiveDropPlan([archive], preferred: .preview).mode == .preview)
        let browser = ArchiveBrowser(executable: tool)
        let model = ArchiveModel(queue: ArchiveQueue(executable: tool, showFiles: { _ in }), browser: browser)
        model.acceptDrop(batch)
        require(model.mode == .unpack && model.queue.tasks.isEmpty)
        model.acceptDrop(pack)
        require(model.mode == .pack && model.inputs == pack.urls && model.queue.tasks.isEmpty)
        let preview = try ArchiveDropPlan([archive], preferred: .preview)
        model.acceptDrop(preview)
        try await until { !browser.busy }
        guard var catalog = browser.catalog, let info = catalog.sourceInfo else { fatalError(browser.error) }
        require(info.source == archive && info.volumeCount == 1 && info.packedSize > 0)
        require(catalog.fileCount == 3 && catalog.items.count == 4 && catalog.unpackedBytes == content.count + 7)
        require(catalog.selectedBytes == catalog.unpackedBytes)
        let rows = try await catalog.search("报告")
        require(rows.count == 2)
        catalog.selectMatches(rows, choice: .only)
        require(catalog.selected == 2 && catalog.selectedBytes == content.count + 4)
        let rootFile = try await catalog.search("记录")
        catalog.selectMatches(rootFile, choice: .add)
        require(catalog.all && catalog.selection == nil)
        catalog.selectMatches(rows, choice: .remove)
        require(catalog.selectedBytes == 3 && catalog.selection == [text.lastPathComponent])
        catalog.selectMatches([], choice: .only)
        require(catalog.selectedBytes == 3)
        let directoryIndex = catalog.items.firstIndex { $0.isDirectory }!
        catalog.selectMatches([directoryIndex], choice: .only)
        require(catalog.selection == [dir.lastPathComponent] && catalog.selectedBytes == content.count + 4)
        print("PASS: drop routing without auto-submit, full archive sizes, only/add/remove search matches and directory selection")

        let member = catalog.items.first { $0.path.hasSuffix(".md") }!
        let viewer = ArchivePreviewLoader(executable: tool)
        viewer.load(member, from: catalog, source: archive, password: "", access: nil)
        try await until { if case .loading = viewer.state { return false }; return true }
        func inspect() throws -> URL {
            guard case .available(let item) = viewer.state else { fatalError("no preview") }
            try require(Data(contentsOf: item.file) == content)
            try require(fm.contentsOfDirectory(atPath: item.directory.path) == [nested.lastPathComponent])
            return item.directory
        }
        let prepared = try inspect()
        viewer.close()
        try await until { !fm.fileExists(atPath: prepared.path) }
        viewer.load(member, from: catalog, source: archive, password: "", access: nil)
        viewer.close()
        try await Task.sleep(nanoseconds: 100_000_000)
        guard case .loading = viewer.state else { fatalError("stale preview") }
        print("PASS: Quick Look prepares only selected bytes, close cleans private files and rejects stale completions")
    }
}
