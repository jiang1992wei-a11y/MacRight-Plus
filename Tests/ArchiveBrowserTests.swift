import Foundation

// 以独立临时目录模拟 XPC 返回的挂载点，不附加设备、不访问真实挂载卷。
private final class TestMounts: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URL] = []
    var points: [URL] {
        get { lock.withLock { values } }
        set { lock.withLock { values = newValue } }
    }
}

@main @MainActor
struct ArchiveBrowserTests {
    static func main() async throws {
        let entries = (0..<40_000).map { ArchiveMember(path: "第\($0)项.txt", isDirectory: false, size: 8) }
        var catalog = ArchiveCatalog(entries)
        let cancelled = Task { try await catalog.search("txt") }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            fatalError("cancelled search returned a result")
        } catch is CancellationError {}
        catalog.query = "  第1234项.TXT   "
        let rows = try await catalog.search(catalog.searchTerm)
        precondition(rows.count == 1 && catalog.items[rows[0]].path == "第1234项.txt")
        catalog.toggle(rows[0])
        precondition(catalog.mark(rows[0]) == .none && catalog.selected == entries.count - 1)
        print("PASS: cancellable background search, trimmed query and reusable result indices")

        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("MacRight-Browser-\(UUID())", isDirectory: true)
        let volume = base.appendingPathComponent("模拟挂载点", isDirectory: true)
        let dir = volume.appendingPathComponent("资料", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let a = dir.appendingPathComponent("甲.txt")
        try Data([1]).write(to: a)
        try Data([2]).write(to: dir.appendingPathComponent("乙.txt"))
        let image = try DiskImageEngine().create(inputs: [a], destination: base, name: "加密映像",
                                                 format: "DMG", mode: "compressed", password: UUID().uuidString) { _ in }
        let fake = TestMounts()
        let browser = ArchiveBrowser(executable: base.appendingPathComponent("无需运行7zz")) { _, _ in fake.points }
        func waitFor(_ ready: () -> Bool) async throws {
            let limit = Date().addingTimeInterval(10)
            while !ready() {
                guard Date() < limit else { throw ArchiveFailure.message("等待浏览状态超时。") }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        browser.open(image)
        try await waitFor { !browser.busy }
        precondition(browser.catalog == nil && browser.status.contains("已加密"))
        fake.points = [volume]
        browser.synchronizeMounts()
        try await waitFor { browser.mounts == [volume] }
        browser.run(.readVolume, volume: volume)
        try await waitFor { !browser.busy }
        var previous = browser.catalog!
        previous.enter(previous.items.firstIndex { $0.path == "资料" }!)
        previous.toggleAll()
        previous.toggle(previous.items.firstIndex { $0.path == "资料/甲.txt" }!)
        previous.query = "甲"
        browser.catalog = previous
        try Data([3]).write(to: dir.appendingPathComponent("新增.txt"))
        browser.refresh()
        try await waitFor { !browser.busy }
        let fresh = browser.catalog!
        precondition(fresh.id != previous.id && fresh.count == 3 && fresh.mountedRoot == volume)
        precondition(fresh.folder == "资料" && fresh.query == "甲" && fresh.selection == ["资料/甲.txt"])
        try fm.removeItem(at: a)
        browser.refresh()
        try await waitFor { !browser.busy }
        precondition(browser.catalog?.hasSelection == false)
        print("PASS: encrypted image refresh stays on volume, retaining only surviving selections")

        fake.points = []
        browser.didUnmount(volume)
        precondition(browser.catalog == nil && browser.mounts.isEmpty)
        fake.points = [volume]
        browser.synchronizeMounts()
        try await waitFor { browser.mounts == [volume] }
        precondition(browser.catalog == nil)
        browser.run(.readVolume, volume: volume)
        try await waitFor { !browser.busy }
        precondition(browser.catalog?.count == 2)
        fake.points = []
        browser.refresh()
        try await waitFor { !browser.busy }
        precondition(browser.catalog == nil && browser.mounts.isEmpty && !browser.error.isEmpty)
        browser.clear()
        precondition(browser.source == nil && browser.mounts.isEmpty)
        print("PASS: external eject, same-path remount and stale volume recovery")
    }
}
