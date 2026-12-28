import AppKit
import UniformTypeIdentifiers

// 直接调用 AppKit 文件承诺的委托和指定操作队列。无需操作鼠标、粘贴板或真实宗卷。
@main @MainActor
struct ArchiveDragTests {
    // 与 AppKit 一样，仅在委托指定的后台队列内传递这组固定对象，期间不再修改属性。
    private struct Delivery: @unchecked Sendable {
        let provider: NSFilePromiseProvider
        let delegate: NSFilePromiseProviderDelegate
    }

    private static func deliver(_ provider: NSFilePromiseProvider, to url: URL,
                                gate: DispatchSemaphore? = nil) async -> Error? {
        let delivery = Delivery(provider: provider, delegate: provider.delegate!)
        let queue = delivery.delegate.operationQueue!(for: provider)
        precondition(queue != OperationQueue.main)
        return await withCheckedContinuation { continuation in
            queue.addOperation {
                precondition(!Thread.isMainThread)
                delivery.delegate.filePromiseProvider(delivery.provider, writePromiseTo: url) { error in
                    continuation.resume(returning: error)
                    if let gate { precondition(gate.wait(timeout: .now() + 10) == .success) }
                }
            }
        }
    }

    private static func drained() async throws {
        let end = Date().addingTimeInterval(10)
        while ArchiveDragTransfers.shared.activeCount > 0 {
            if Date() >= end { throw ArchiveFailure.message("拖出后未释放队列。") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private static func mustFail(_ block: () throws -> Void) {
        do { try block(); fatalError("Unexpected success") } catch {}
    }

    private static func testRestrictedDestination(_ dest: URL, tool: URL, listing: ArchiveListing,
                                                  file: ArchiveMember, folder: ArchiveMember, password: String) throws {
        let fm = FileManager.default
        let engine = ArchiveEngine(executable: tool)
        let output = ArchivePromiseOutput(engine: engine)
        var privateCopies = [URL]()
        func limited(_ member: ArchiveMember, to target: URL) throws {
            try output.deliver(to: target, mountedRoot: nil) { location in
                if location == target { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)) }
                precondition(location.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path ==
                             fm.temporaryDirectory.standardizedFileURL.path)
                privateCopies.append(location.deletingLastPathComponent())
                try engine.export(member, from: listing.info, to: location, password: password)
            }
        }
        let copy = dest.appendingPathComponent("受限位置.txt")
        let directory = dest.appendingPathComponent("受限文件夹", isDirectory: true)
        try limited(file, to: copy)
        try limited(folder, to: directory)
        let expected = try Data(contentsOf: copy)
        precondition(expected == Data([file.path.hasPrefix("甲/") ? 0 : 1]))
        mustFail { try limited(file, to: copy) }
        mustFail { try limited(folder, to: directory) }
        precondition(privateCopies.count == 4 && privateCopies.allSatisfy { !fm.fileExists(atPath: $0.path) })
        mustFail { try output.deliver(to: copy, mountedRoot: dest) { _ in fatalError("image contains destination") } }
        // 显式走跨卷路径，检查写入目标名、隔离属性与冲突保护。
        let attr = "com.apple.quarantine"
        // 沙盒生成的文件可能已被系统标记，禁止覆盖该标记。命令行测试才需自行补上。
        let existing = try engine.quarantineData(copy)
        let data = existing ?? Data("0081;12345678;MacRightTests;".utf8)
        if existing == nil {
            let tagged = data.withUnsafeBytes { setxattr(copy.path, attr, $0.baseAddress, $0.count, 0, XATTR_CREATE) }
            precondition(tagged == 0)
        }
        let crossFile = dest.appendingPathComponent("跨卷.txt")
        let crossFolder = dest.appendingPathComponent("跨卷文件夹", isDirectory: true)
        try output.copyFile(copy, to: crossFile)
        try output.copyDirectory(directory, to: crossFolder)
        let marker = try engine.quarantineData(crossFile)
        let contents = try fm.contentsOfDirectory(atPath: crossFolder.path)
        if existing == nil { precondition(marker == data) }
        else { precondition(marker?.isEmpty == false) }
        precondition(Set(contents) == ["同名.txt", "其他.txt"])
        mustFail { try output.copyFile(copy, to: crossFile) }
        mustFail { try output.copyDirectory(directory, to: crossFolder) }
        let link = dest.appendingPathComponent("已存在链接")
        try fm.createSymbolicLink(at: link, withDestinationURL: copy)
        mustFail { try output.copyFile(copy, to: link) }
        let bytes = try Data(contentsOf: copy)
        precondition(bytes == expected)
        let cancelled = dest.appendingPathComponent("取消跨卷")
        mustFail { try output.copyFile(copy, to: cancelled) { engine.cancel() } }
        precondition(!fm.fileExists(atPath: cancelled.path))
        let replacement = Data("保留其他文件".utf8)
        let newEngine = ArchiveEngine(executable: tool)
        mustFail {
            try ArchivePromiseOutput(engine: newEngine).copyFile(copy, to: cancelled) {
                try! fm.removeItem(at: cancelled)
                try! replacement.write(to: cancelled, options: .withoutOverwriting)
                newEngine.cancel()
            }
        }
        let untouched = try Data(contentsOf: cancelled)
        precondition(untouched == replacement)
        print("PASS: private staging on EPERM, exclusive cross-volume delivery, quarantine and identity-aware cancellation")
    }

    static func main() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("MacRight-Drag-\(UUID())", isDirectory: true)
        let dest = base.appendingPathComponent("拖放位置", isDirectory: true)
        let first = base.appendingPathComponent("甲", isDirectory: true)
        let second = base.appendingPathComponent("乙", isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        for (i, dir) in [first, second].enumerated() {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            try Data([UInt8(i)]).write(to: dir.appendingPathComponent("同名.txt"))
            try Data([5]).write(to: dir.appendingPathComponent("其他.txt"))
        }
        let tool = URL(fileURLWithPath: CommandLine.arguments[1])
        let engine = ArchiveEngine(executable: tool)
        let password = "临时-" + UUID().uuidString
        let job = ArchiveJob(inputs: [first, second], destination: base, format: .seven, level: .fast,
                             name: "归档", password: password, hideNames: true, extracting: false, here: false)
        let source = try engine.run(job) { _ in }[0]
        let listing = try engine.listing(source, password: password)
        var catalog = ArchiveCatalog(listing.members, sourceInfo: listing.info)
        let folders = ArchiveDragRequest.selected(in: catalog)
        precondition(folders.count == 2 && folders.allSatisfy(\.isDirectory))
        catalog.toggleAll()
        for i in catalog.items.indices where catalog.items[i].path.hasSuffix("/同名.txt") { catalog.toggle(i) }
        let files = ArchiveDragRequest.selected(in: catalog)
        precondition(files.count == 2 && files.allSatisfy { !$0.isDirectory })
        let transfers = ArchiveDragTransfers.shared
        var errors = [String]()
        func begin(_ items: [ArchiveMember], secret: String?) throws -> ArchiveDragBatch {
            let request = ArchiveDragRequest(source: source, members: items, password: secret, mountedRoot: nil,
                                             access: ArchiveDirectoryAccess(base), sourceInfo: listing.info)
            return try transfers.begin(request, executable: tool) { errors.append($0) }
        }
        let batch = try begin(files, secret: password)
        precondition(transfers.activeCount == 1 && batch.providers.count == 2)
        let names = batch.providers.map {
            $0.delegate!.filePromiseProvider($0, fileNameForType: $0.fileType)
        }
        precondition(names == ["同名.txt", "同名 2.txt"] && batch.providers.allSatisfy { $0.userInfo == nil })
        for (i, provider) in batch.providers.enumerated() {
            let output = dest.appendingPathComponent("接收方改名-\(i).txt")
            let failure = await deliver(provider, to: output)
            if let failure { throw failure }
            let bytes = try Data(contentsOf: output)
            precondition(bytes == Data([files[i].path.hasPrefix("甲/") ? 0 : 1]))
        }
        try await drained()
        precondition(errors.isEmpty)
        let tree = try begin([folders[0]], secret: password)
        let folder = dest.appendingPathComponent("交付目录", isDirectory: true)
        precondition(tree.providers[0].fileType == UTType.folder.identifier)
        if let error = await deliver(tree.providers[0], to: folder) { throw error }
        try await drained()
        let contents = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(Set(contents) == ["同名.txt", "其他.txt"])
        print("PASS: native promises, encrypted files, same-name selection, exact receiver paths and folder export")

        let conflict = try begin([files[0]], secret: password)
        let existing = folder.appendingPathComponent("其他.txt")
        let failed = await deliver(conflict.providers[0], to: existing)
        try await drained()
        let preserved = try Data(contentsOf: existing)
        precondition(failed != nil && preserved == Data([5]) && errors.count == 1)
        let wrong = try begin([files[0]], secret: "试错")
        let discarded = dest.appendingPathComponent("不应生成")
        let bad = await deliver(wrong.providers[0], to: discarded)
        try await drained()
        precondition(bad != nil && errors.count == 2 && errors.allSatisfy { !$0.contains(password) && !$0.contains("试错") })
        mustFail { _ = try begin([], secret: password) }
        mustFail { _ = try begin(Array(repeating: files[0], count: 257), secret: password) }
        mustFail { _ = try begin([ArchiveMember(path: "../越界", isDirectory: false, size: 0)], secret: password) }
        let pending = try begin(files, secret: password)
        var didStop = false
        transfers.cancelAll { didStop = true }
        precondition(didStop && transfers.activeCount == 0)
        let cancelled = await deliver(pending.providers[0], to: discarded)
        precondition(cancelled != nil && !fm.fileExists(atPath: discarded.path))
        // 接收方仍在处理完成回调时，退出不能提前回复，也不能删除已正式交付的内容。
        let active = try begin([files[0]], secret: password)
        let gate = DispatchSemaphore(value: 0)
        let completed = dest.appendingPathComponent("已交付")
        let failure = await deliver(active.providers[0], to: completed, gate: gate)
        precondition(failure == nil)
        didStop = false
        transfers.cancelAll { didStop = true }
        precondition(!didStop && transfers.activeCount == 1)
        gate.signal()
        try await drained()
        precondition(didStop && fm.fileExists(atPath: completed.path))
        print("PASS: conflict protection, actionable errors, cancelled promises and clean termination")

        try testRestrictedDestination(dest, tool: tool, listing: listing, file: files[0], folder: folders[0], password: password)

        let root = base.appendingPathComponent("模拟卷", isDirectory: true)
        let nested = root.appendingPathComponent("顶层/资料", isDirectory: true)
        try fm.createDirectory(at: nested.appendingPathComponent("空目录"), withIntermediateDirectories: true)
        try Data([9]).write(to: nested.appendingPathComponent("文档"))
        try fm.createSymbolicLink(at: nested.appendingPathComponent("链接"), withDestinationURL: first)
        let mounted = try engine.listMounted(root)
        let member = mounted.first { $0.path == "顶层/资料/文档" }!
        let directory = mounted.first { $0.path == "顶层/资料" }!
        let quick = dest.appendingPathComponent("单文件")
        try engine.exportMounted(member, from: root, image: source, to: quick, preview: true)
        let bytes = try Data(contentsOf: quick)
        precondition(bytes == Data([9]))
        let exported = dest.appendingPathComponent("单目录")
        try engine.exportMounted(directory, from: root, image: source, to: exported)
        let exportedContents = try fm.contentsOfDirectory(atPath: exported.path)
        precondition(Set(exportedContents) == ["文档", "空目录"])
        mustFail { try engine.exportMounted(member, from: root, image: source, to: quick) }
        mustFail { try engine.exportMounted(directory, from: root, image: source, to: discarded, preview: true) }
        mustFail { try engine.exportMounted(member, from: root, image: source, to: nested.appendingPathComponent("不应生成")) }
        let larger = ArchiveMember(path: member.path, isDirectory: false, size: ArchiveEngine.previewLimit + 1)
        mustFail { try engine.exportMounted(larger, from: root, image: source, to: discarded, preview: true) }
        do {
            try engine.exportMounted(member, from: root, image: source, to: discarded) { if $0 > 0 { engine.cancel() } }
            fatalError("Cancelled extraction was published")
        } catch ArchiveFailure.cancelled {}
        let outputs = try fm.contentsOfDirectory(atPath: dest.path)
        precondition(!fm.fileExists(atPath: discarded.path) && !outputs.contains { $0.hasPrefix(".MacRight-") })
        print("PASS: mounted file preview, nested folder, link exclusion, size limit and staging cleanup")
    }
}
