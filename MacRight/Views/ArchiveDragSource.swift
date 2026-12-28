import SwiftUI
import AppKit
import UniformTypeIdentifiers

// 只在拖动开始时取快照。口令和临时目录授权由这一次传输持有，不写入粘贴板。
struct ArchiveDragRequest {
    let source: URL
    let members: [ArchiveMember]
    let password: String?
    let mountedRoot: URL?
    let access: ArchiveDirectoryAccess?
    let sourceInfo: ArchiveSourceInfo?

    static func selected(in catalog: ArchiveCatalog) -> [ArchiveMember] {
        // 整个子目录都选中时只承诺该目录，避免在访达中重复生成子文件。
        if let selected = catalog.selection {
            let paths = Set(selected)
            return catalog.items.filter { paths.contains($0.path) }
        }
        var root = catalog
        root.folder = ""
        return root.folderContents.map { root.items[$0] }
    }

    fileprivate func names() throws -> [String] {
        guard !members.isEmpty else { throw ArchiveFailure.message("请先勾选要拖出的项目。") }
        guard members.count <= 256 else {
            throw ArchiveFailure.message("一次最多拖出 256 个独立项目，文件夹内的文件不单独计数。请改用「提取所选项目」。")
        }
        guard source.isFileURL, mountedRoot?.isFileURL == true || sourceInfo?.source == source else {
            throw ArchiveFailure.message("请重新读取目录后再拖出。")
        }
        if members.contains(where: \.encrypted), password?.isEmpty != false { throw ArchiveFailure.password }
        var used = Set<String>()
        var nextNumber = [String: Int]()
        return try members.map { member in
            let parts = member.path.components(separatedBy: "/")
            guard parts.count <= 256, parts.allSatisfy(ArchiveEngine.validComponent),
                  let name = parts.last else { throw ArchiveEngine.unsafeEntry }
            let key = name.lowercased()
            if used.insert(key).inserted { return name }
            // 来自不同目录的同名文件在一次拖动内分配不同承诺名。已有的目标由接收方命名。
            let stem = member.isDirectory ? name : (name as NSString).deletingPathExtension
            let suffix = name.dropFirst(stem.count)
            var number = nextNumber[key] ?? 2
            var unique: String
            repeat {
                unique = stem + " \(number)" + suffix
                number += 1
            } while !used.insert(unique.lowercased()).inserted
            nextNumber[key] = number
            return unique
        }
    }
}

/// 访达有时只授予最终文件名的写入权，不允许在旁边创建暂存目录，甚至不能预查这个名字。
/// 正常路径保持同卷原子发布。受限时先在私有目录完成解压、校验和隔离，再排他交付。
struct ArchivePromiseOutput {
    let engine: ArchiveEngine
    private static let conflict = ArchiveFailure.message("目标中已有同名项目，请选择其他位置或名称。")

    static func permissionDenied(_ error: Error) -> Bool {
        let ns = error as NSError
        return (ns.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(ns.code)) ||
            (ns.domain == NSCocoaErrorDomain && [NSFileWriteNoPermissionError, NSFileReadNoPermissionError].contains(ns.code))
    }

    func deliver(to destination: URL, mountedRoot: URL?, export: (URL) throws -> Void) throws {
        guard destination.isFileURL, [nil, "", "localhost"].contains(destination.host),
              destination.query == nil, destination.fragment == nil, !destination.pathComponents.contains(".."),
              ArchiveEngine.validComponent(destination.lastPathComponent) else { throw ArchiveEngine.unsafeEntry }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        if let mountedRoot {
            let root = mountedRoot.resolvingSymlinksInPath().standardizedFileURL
            let actual = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            guard !actual.pathComponents.starts(with: root.pathComponents, by: {
                $0.caseInsensitiveCompare($1) == .orderedSame
            }) else {
                throw ArchiveFailure.message("请拖到源映像外的目录。")
            }
        }
        do {
            try export(destination)
            return
        } catch where Self.permissionDenied(error) {
            try engine.checkpoint()
        }
        let scratch = try ArchiveScratch.create(in: FileManager.default.temporaryDirectory)
        defer { ArchiveScratch.remove(scratch) }
        let staged = scratch.appendingPathComponent("item")
        try export(staged)
        if try move(staged, to: destination) { return }
        var info = stat()
        guard lstat(staged.path, &info) == 0 else { throw ArchiveEngine.unsafeEntry }
        if info.st_mode & S_IFMT == S_IFDIR {
            try copyDirectory(staged, to: destination)
        } else {
            try copyFile(staged, to: destination)
        }
    }

    // 不依赖目标存在性查询。即使检查期间有同名文件出现也绝不替换。
    private func move(_ source: URL, to target: URL) throws -> Bool {
        try engine.checkpoint()
        if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        switch code {
        case EEXIST, ENOTEMPTY: throw Self.conflict
        case EXDEV, EPERM, EACCES, ENOTSUP, EINVAL: return false
        default: throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
    }

    // 跨卷目录在目标卷的系统临时位置组装。没有可安全发布的同卷目录时不向目标合并写入。
    func copyDirectory(_ source: URL, to destination: URL) throws {
        let unavailable = ArchiveFailure.message("无法在此位置安全写入整个文件夹，请改用「提取所选项目」并授权目标目录。")
        guard let local = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                       appropriateFor: destination, create: true) else { throw unavailable }
        defer { _ = rmdir(local.path) }
        let work = try ArchiveScratch.create(in: local)
        defer { ArchiveScratch.remove(work) }
        let tree = work.appendingPathComponent("item", isDirectory: true)
        var pending = [(source, tree)]
        while let (input, output) = pending.popLast() {
            try engine.checkpoint()
            guard mkdir(output.path, 0o700) == 0 else { throw unavailable }
            try engine.inspect(output, extracting: true, quarantine: engine.quarantineData(input))
            try engine.forEachChild(input) { child in
                var info = stat()
                guard ArchiveEngine.validComponent(child.lastPathComponent), lstat(child.path, &info) == 0 else {
                    throw ArchiveEngine.unsafeEntry
                }
                let target = output.appendingPathComponent(child.lastPathComponent)
                if info.st_mode & S_IFMT == S_IFDIR { pending.append((child, target)) }
                else { try copyFile(child, to: target) }
            }
        }
        guard try move(tree, to: destination) else { throw unavailable }
    }

    // 只向本次独占创建的文件句柄写入。失败清理也只匹配原始设备和 inode。
    func copyFile(_ source: URL, to destination: URL, didWrite: () -> Void = {}) throws {
        try engine.checkpoint()
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ArchiveEngine.unsafeEntry }
        let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? reader.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw ArchiveEngine.unsafeEntry
        }
        let quarantine = try engine.quarantineData(source)
        let target = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                          mode_t(0o600 | (info.st_mode & 0o111)))
        guard target >= 0 else {
            let code = errno
            if code == EEXIST || code == ELOOP { throw Self.conflict }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        let writer = FileHandle(fileDescriptor: target, closeOnDealloc: true)
        var created = stat()
        guard fstat(target, &created) == 0 else {
            throw ArchiveFailure.message("无法核验新文件，请检查拖放位置并改用「提取所选项目」。")
        }
        func isOriginal() -> Bool {
            var current = stat()
            if lstat(destination.path, &current) == 0 {
                return current.st_dev == created.st_dev && current.st_ino == created.st_ino
            }
            // 某些文件承诺只允许写入，不允许按路径查询。通过已打开的唯一句柄核对实际路径。
            guard errno == EPERM || errno == EACCES,
                  fstat(target, &current) == 0, current.st_nlink == 1 else { return false }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(target, F_GETPATH, &path) == 0 else { return false }
            return URL(fileURLWithPath: String(cString: path), isDirectory: false).standardizedFileURL.path ==
                destination.standardizedFileURL.path
        }
        var complete = false
        defer {
            if !complete && isOriginal() { _ = unlink(destination.path) }
            try? writer.close()
        }
        let key = "com.apple.quarantine"
        if let quarantine, fgetxattr(target, key, nil, 0, 0, 0) <= 0 {
            let ok = quarantine.withUnsafeBytes {
                fsetxattr(target, key, $0.baseAddress, $0.count, 0, XATTR_CREATE)
            }
            guard ok == 0 || errno == EEXIST else { throw ArchiveFailure.message("无法保留下载文件的系统隔离标记。") }
        }
        var remaining = info.st_size
        while remaining > 0 {
            try engine.checkpoint()
            guard let data = try reader.read(upToCount: Int(min(remaining, 1_048_576))), !data.isEmpty else {
                throw ArchiveFailure.message("暂存文件读取不完整，请重试。")
            }
            try writer.write(contentsOf: data)
            remaining -= Int64(data.count)
            didWrite()
        }
        try engine.checkpoint()
        guard isOriginal() else { throw ArchiveFailure.message("拖放目标已变化，已停止写入。") }
        try writer.close()
        complete = true
    }
}

// AppKit 的 draggingSession 结束时，接收方可能还没有请求写入。持有传输直到所有回调完成，
// 等待升级或退出时只在后台导出已停止、暂存目录已清理之后告知宿主。
@MainActor
final class ArchiveDragTransfers {
    static let shared = ArchiveDragTransfers()
    private var batches = [UUID: ArchiveDragBatch]()
    private var onStop: (() -> Void)?
    private init() {}
    var activeCount: Int { batches.count }

    func begin(_ request: ArchiveDragRequest, executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "7zz"),
               onError: @escaping @MainActor (String) -> Void) throws -> ArchiveDragBatch {
        guard onStop == nil else { throw ArchiveFailure.cancelled }
        guard let executable else { throw ArchiveFailure.message("找不到压缩引擎，请重新安装 MacRight+。") }
        let batch = try ArchiveDragBatch(request, executable: executable, onError: onError)
        batches[batch.id] = batch
        return batch
    }

    fileprivate func finished(_ id: UUID) {
        batches[id] = nil
        if batches.isEmpty, let done = onStop {
            onStop = nil
            done()
        }
    }

    func cancelAll(_ completion: @escaping () -> Void) {
        guard !batches.isEmpty else { completion(); return }
        if let previous = onStop { onStop = { previous(); completion() }; return }
        onStop = completion
        for batch in Array(batches.values) { batch.cancel() }
    }
}

final class ArchiveDragBatch: NSObject, NSDraggingSource, @unchecked Sendable {
    let id = UUID()
    private let executable: URL
    private let lock = NSLock()
    private var request: ArchiveDragRequest?
    private var pending: Set<Int>
    private var running: [Int: (ArchiveEngine, DiskImageClient)] = [:]
    @MainActor private var onError: ((String) -> Void)?
    @MainActor private var expiry: Task<Void, Never>?
    @MainActor private(set) var providers: [NSFilePromiseProvider] = []
    @MainActor private var delegates: [Promise] = []

    @MainActor fileprivate init(_ request: ArchiveDragRequest, executable: URL,
                                onError: @escaping @MainActor (String) -> Void) throws {
        let names = try request.names()
        self.request = request
        self.executable = executable
        self.onError = onError
        pending = Set(names.indices)
        super.init()
        for (index, name) in names.enumerated() {
            let member = request.members[index]
            let fileType = UTType(filenameExtension: (name as NSString).pathExtension, conformingTo: .data)
            let type: UTType = member.isDirectory ? .folder : fileType ?? .data
            let delegate = Promise(batch: self, index: index, name: name)
            delegates.append(delegate) // NSFilePromiseProvider.delegate 是弱引用
            providers.append(NSFilePromiseProvider(fileType: type.identifier, delegate: delegate))
        }
    }

    // 在后台队列同步履行文件承诺，不在 AppKit 的文件协调回调之外另起写入任务。
    private final class Promise: NSObject, NSFilePromiseProviderDelegate {
        static let queue: OperationQueue = {
            let queue = OperationQueue()
            queue.name = "com.macright.archive.drag"
            queue.qualityOfService = .userInitiated
            queue.maxConcurrentOperationCount = 1
            return queue
        }()
        weak var batch: ArchiveDragBatch?
        let index: Int
        let name: String
        init(batch: ArchiveDragBatch, index: Int, name: String) {
            self.batch = batch
            self.index = index
            self.name = name
        }

        func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.queue }
        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
            name
        }
        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) {
            guard let batch else { completionHandler(ArchiveFailure.cancelled); return }
            batch.write(index, to: url, completion: completionHandler)
        }
    }

    private func write(_ index: Int, to destination: URL, completion: (Error?) -> Void) {
        let engine = ArchiveEngine(executable: executable)
        let client = DiskImageClient()
        let snapshot = lock.withLock { () -> ArchiveDragRequest? in
            guard pending.remove(index) != nil, let request else { return nil }
            running[index] = (engine, client)
            return request
        }
        guard let snapshot else { completion(ArchiveFailure.cancelled); return }
        defer { withExtendedLifetime(snapshot.access) {} }
        let message: String?
        do {
            try ArchivePromiseOutput(engine: engine).deliver(to: destination, mountedRoot: snapshot.mountedRoot) { output in
                let member = snapshot.members[index]
                if let root = snapshot.mountedRoot {
                    guard try client.contains(snapshot.source, mount: root) else {
                        throw ArchiveFailure.message("挂载点已变化，请重新浏览映像。")
                    }
                    try engine.exportMounted(member, from: root, image: snapshot.source, to: output)
                } else if let info = snapshot.sourceInfo {
                    try engine.export(member, from: info, to: output, password: snapshot.password)
                } else { throw ArchiveEngine.unsafeEntry }
            }
            message = nil
            completion(nil)
        } catch ArchiveFailure.cancelled {
            message = nil
            completion(ArchiveFailure.cancelled)
        } catch {
            let text = Self.reason(error)
            message = text
            completion(ArchiveFailure.message(text))
        }
        DispatchQueue.main.async { [self] in
            lock.withLock { running[index] = nil }
            if let message { onError?(message); onError = nil }
            checkFinished()
        }
    }

    fileprivate static func reason(_ error: Error) -> String {
        if case ArchiveFailure.password = error { return "请在预览中输入正确的压缩包密码后再拖出。" }
        if ArchivePromiseOutput.permissionDenied(error) {
            return "无法访问原文件或拖放位置，请在预览中选择「提取」并授权目录。"
        }
        return "拖出失败。\(error.localizedDescription)"
    }

    @MainActor func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    @MainActor func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if operation.isEmpty { cancel() }
        else { checkFinished() }
    }

    @MainActor func cancel() {
        let workers = lock.withLock {
            request = nil
            pending.removeAll()
            return Array(running.values)
        }
        for (engine, client) in workers { engine.cancel(); client.cancel() }
        checkFinished()
    }

    @MainActor private func checkFinished() {
        expiry?.cancel()
        let state = lock.withLock { () -> (idle: Bool, done: Bool) in
            let done = pending.isEmpty && running.isEmpty
            if done { request = nil }
            return (running.isEmpty, done)
        }
        if state.done {
            onError = nil
            ArchiveDragTransfers.shared.finished(id)
        } else if state.idle {
            // 有些接收方跳过了冲突项目，不会再索取对应的承诺。只清理空闲批次。
            expiry = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 120_000_000_000) } catch { return }
                if let self, self.lock.withLock({ self.running.isEmpty }) { self.cancel() }
            }
        }
    }
}

/// 用作 SwiftUI 图标或文本上的透明拖动区域，准备工作只在越过拖动阈值时执行。
struct ArchiveDragSource: NSViewRepresentable {
    let label: String
    let prepare: @MainActor () -> ArchiveDragRequest?
    let onError: @MainActor (String) -> Void

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {
        view.prepare = prepare
        view.onError = onError
        view.toolTip = label
        view.setAccessibilityLabel(label)
        view.enabled = context.environment.isEnabled
    }

    final class Handle: NSView {
        var prepare: (@MainActor () -> ArchiveDragRequest?)?
        var onError: (@MainActor (String) -> Void)?
        var enabled = true
        private var pressed: NSPoint?
        override func resetCursorRects() {
            if enabled { addCursorRect(bounds, cursor: .openHand) }
        }
        override func mouseDown(with event: NSEvent) { pressed = enabled ? event.locationInWindow : nil }
        override func mouseUp(with event: NSEvent) { pressed = nil }
        override func mouseDragged(with event: NSEvent) {
            guard enabled, let start = pressed, let onError else { return }
            let now = event.locationInWindow
            guard hypot(start.x - now.x, start.y - now.y) >= 3 else { return }
            pressed = nil
            guard let request = prepare?() else { return }
            do {
                let batch = try ArchiveDragTransfers.shared.begin(request, onError: onError)
                let point = convert(now, from: nil)
                let frame = NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32)
                var icons = [String: NSImage]()
                let items = batch.providers.map { provider in
                    let item = NSDraggingItem(pasteboardWriter: provider)
                    let id = provider.fileType
                    let icon = icons[id] ?? NSWorkspace.shared.icon(for: UTType(id) ?? .data)
                    icons[id] = icon
                    item.setDraggingFrame(frame, contents: icon)
                    return item
                }
                let session = beginDraggingSession(with: items, event: event, source: batch)
                session.draggingFormation = .stack
            } catch { onError(ArchiveDragBatch.reason(error)) }
        }
    }
}
