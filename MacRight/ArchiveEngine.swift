import Foundation
import Darwin

/// 标识单个卷文件的身份和内容版本。修改、替换、增删任一分卷都必须重新制作快照。
fileprivate struct ArchiveFileVersion: Equatable, Sendable {
    let file: URL
    let size: Int64
    private let device: dev_t
    private let inode: ino_t
    private let modified: time_t
    private let changed: time_t
    private let modifiedNS: Int
    private let changedNS: Int

    init(_ file: URL, directory: Bool = false) throws {
        var s = stat()
        guard lstat(file.path, &s) == 0, (s.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFREG),
              s.st_size >= 0 else { throw ArchiveEngine.unsafeEntry }
        self.file = file
        size = s.st_size
        device = s.st_dev
        inode = s.st_ino
        modified = s.st_mtimespec.tv_sec
        changed = s.st_ctimespec.tv_sec
        modifiedNS = s.st_mtimespec.tv_nsec
        changedNS = s.st_ctimespec.tv_nsec
    }
}

/// 目录与源卷版本一起返回。拖出时只需保留这些信息，无需额外保留整个目录树。
struct ArchiveSourceInfo: Sendable {
    let source: URL
    let packedSize: Int64
    let methods: [String]
    let encrypted: Bool
    fileprivate let versions: [ArchiveFileVersion]
    var volumeCount: Int { versions.count }
}

struct ArchiveListing: Sendable {
    let members: [ArchiveMember]
    let info: ArchiveSourceInfo
}

/// 仅在同一个队列任务等待重输密码时持有加密源包。解压结果、明文中间文件另行暂存。
final class ArchiveSnapshotCache: @unchecked Sendable {
    fileprivate final class Copy {
        let folder: URL
        let sources: [ArchiveFileVersion]
        private let parent: URL
        private let scoped: Bool
        private var copies = [ArchiveFileVersion]()
        private var directory: ArchiveFileVersion?

        init(parent: URL, sources: [ArchiveFileVersion]) throws {
            self.parent = parent
            self.sources = sources
            self.folder = try ArchiveScratch.create(in: parent)
            self.scoped = parent.startAccessingSecurityScopedResource()
        }

        func seal(_ files: [URL]) throws {
            copies = try files.map { try ArchiveFileVersion($0) }
            directory = try ArchiveFileVersion(folder, directory: true)
        }

        func matches(_ files: [ArchiveFileVersion], in destination: URL) -> Bool {
            guard files == sources, parent.path == destination.path, copies.count == files.count,
                  let directory, directory == (try? ArchiveFileVersion(folder, directory: true)) else { return false }
            return copies.allSatisfy { $0 == (try? ArchiveFileVersion($0.file)) }
        }

        deinit {
            let remove: @Sendable () -> Void = { [folder, parent, scoped] in
                ArchiveScratch.remove(folder)
                if scoped { parent.stopAccessingSecurityScopedResource() }
            }
            if Thread.isMainThread { DispatchQueue.global(qos: .utility).async(execute: remove) }
            else { remove() }
        }
    }

    private let lock = NSLock()
    private var saved: Copy?

    fileprivate func take() -> Copy? {
        lock.withLock { defer { saved = nil }; return saved }
    }

    fileprivate func store(_ copy: Copy) { lock.withLock { saved = copy } }
    func clear() { _ = take() }
}

/// 每个任务一个实例。后台工作、暂停、恢复及取消共享的状态由同一把条件锁保护。
/// 密码只经匿名管道交给内置引擎。
final class ArchiveEngine: @unchecked Sendable {
    static let creationPasswordLimit = 99
    static let extractionPasswordLimit = 512
    static let previewLimit: Int64 = 64 * 1024 * 1024
    var onSpaceWarning: (@Sendable (String) -> Void)?

    private let executable: URL
    private let snapshots: ArchiveSnapshotCache?
    private let availableSpace: (URL) throws -> UInt64
    private let clone: (URL, URL) -> Bool
    private let fm = FileManager.default
    private let lock = NSCondition()
    private var stopped = false
    private var paused = false
    private var suspended = false
    private var child: Process?

    init(executable: URL, snapshots: ArchiveSnapshotCache? = nil,
         availableSpace: @escaping (URL) throws -> UInt64 = ArchiveEngine.freeSpace,
         clone: @escaping (URL, URL) -> Bool = { clonefile($0.path, $1.path, UInt32(CLONE_NOFOLLOW)) == 0 }) {
        self.executable = executable
        self.snapshots = snapshots
        self.availableSpace = availableSpace
        self.clone = clone
    }

    func pause() {
        lock.withLock {
            guard !stopped, !paused else { return }
            paused = true
            if let child, child.isRunning { suspended = child.suspend() }
        }
    }

    func resume() {
        lock.withLock { wake() }
    }

    private func wake() {
        if suspended, let child, child.isRunning { _ = child.resume() }
        suspended = false
        paused = false
        lock.broadcast()
    }

    func cancel() {
        lock.withLock {
            stopped = true
            wake()
            if let child, child.isRunning { child.terminate() }
        }
        snapshots?.clear()
    }

    private func waitUntilReady() throws {
        while paused && !stopped { lock.wait() }
        if stopped { throw ArchiveFailure.cancelled }
    }

    func checkpoint() throws {
        try lock.withLock { try waitUntilReady() }
    }

    /// 浏览不在源目录落地。普通归档直接读取清单，压缩 TAR 的中间流仅存于私有临时目录。
    func list(_ source: URL, password: String?) throws -> [ArchiveMember] {
        try listing(source, password: password).members
    }

    func listing(_ source: URL, password: String?) throws -> ArchiveListing {
        guard source.isFileURL else { throw Self.unsafeEntry }
        try validatePassword(password)
        let scope = source.startAccessingSecurityScopedResource()
        defer { if scope { source.stopAccessingSecurityScopedResource() } }
        let work = Self.needsTarPayload(source) ? try staging(in: fm.temporaryDirectory) : nil
        defer { if let work { ArchiveScratch.remove(work) } }
        var packedSize: Int64 = 0
        var input = try prepare(source, in: work ?? fm.temporaryDirectory, snapshotting: false, onTotalBytes: { packedSize = $0 })
        let index = try readManifest(&input, password: password, available: .max, collect: true)
        let members = try index.members()
        let methods = input.filter.map { [$0] } ?? index.methods.sorted()
        let info = ArchiveSourceInfo(source: source, packedSize: packedSize, methods: methods,
                                     encrypted: index.encrypted, versions: input.versions)
        try verifySource(info)
        return ArchiveListing(members: members, info: info)
    }

    private func verifySource(_ info: ArchiveSourceInfo) throws {
        try checkpoint()
        let source = info.source
        let files = source.pathExtension == "001" ? try volumes(base: source.deletingPathExtension()) : [source]
        guard files.count == info.versions.count else { throw Self.selectionError }
        for (file, previous) in zip(files, info.versions) {
            try checkpoint()
            guard try ArchiveFileVersion(file) == previous else { throw Self.selectionError }
        }
    }

    private struct MemberExport {
        let member: ArchiveMember
        let info: ArchiveSourceInfo
        let target: URL
        let preview: Bool
    }

    /// 一项文件承诺对应一个确定的目标。先按完整包内路径安全提取，最后只发布选中的根。
    @discardableResult
    func export(_ member: ArchiveMember, from info: ArchiveSourceInfo, to destination: URL,
                password: String?, preview: Bool = false, progress: @escaping (Double) -> Void = { _ in }) throws -> URL {
        try checkpoint()
        let parts = member.path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 256, parts.allSatisfy({ Self.validComponent(String($0)) }),
              member.size >= 0 else { throw Self.unsafeEntry }
        if preview {
            guard !member.isDirectory else { throw ArchiveFailure.message("请选择单个文件进行快速查看。") }
            guard member.size <= Self.previewLimit else { throw ArchiveFailure.message("快速查看仅支持不超过 64 MiB 的文件。") }
        }
        try validatePassword(password)
        let parent = destination.deletingLastPathComponent()
        let scopes = [info.source, destination, parent].filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        try validateTarget(destination)
        if member.encrypted && password == nil { throw ArchiveFailure.password }
        let work = try staging(in: parent)
        defer { ArchiveScratch.remove(work) }
        let job = ArchiveJob(inputs: [info.source], destination: parent, format: .zip, level: .normal,
                             name: destination.lastPathComponent, password: password, hideNames: false,
                             extracting: true, here: false, selectedPaths: [member.path])
        let request = MemberExport(member: member, info: info, target: destination, preview: preview)
        progress(0)
        _ = try extract(job, work, { _ in }, nil, progress, exporting: request)
        progress(1)
        return destination
    }

    func validateTarget(_ destination: URL) throws {
        guard destination.isFileURL, [nil, "", "localhost"].contains(destination.host),
              destination.query == nil, destination.fragment == nil, !destination.pathComponents.contains(".."),
              Self.validComponent(destination.lastPathComponent) else { throw Self.unsafeEntry }
        var info = stat()
        if lstat(destination.path, &info) == 0 { throw Self.targetExists }
        if errno != ENOENT { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    private static let targetExists = ArchiveFailure.message("目标中已有同名项目，请选择其他位置或名称。")

    @discardableResult
    func publishExact(_ source: URL, to destination: URL) throws -> URL {
        try checkpoint()
        try validateTarget(destination)
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST || code == ENOTEMPTY { throw Self.targetExists }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        return destination
    }

    private func staging(in directory: URL) throws -> URL {
        try checkpoint()
        return try ArchiveScratch.create(in: directory)
    }

    private static func needsTarPayload(_ source: URL) -> Bool {
        let name = source.lastPathComponent.lowercased()
        return [".tar.gz", ".tar.bz2", ".tar.xz", ".tgz", ".tbz", ".tbz2", ".txz"].contains(where: name.hasSuffix)
    }

    private func validatePassword(_ password: String?, creating format: ArchiveFormat? = nil) throws {
        guard let password else { return }
        let limit = format == nil ? Self.extractionPasswordLimit : Self.creationPasswordLimit
        guard !password.isEmpty, password.utf16.count <= limit,
              password.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ArchiveFailure.message("请检查密码长度，密码中不能包含换行或控制字符。")
        }
        guard let format else { return }
        guard format.supportsEncryption else {
            throw ArchiveFailure.message("此格式无法使用密码保护，请改用 ZIP 或 7Z。")
        }
        if format == .zip && !password.utf8.allSatisfy({ (32...126).contains($0) }) {
            throw ArchiveFailure.message("ZIP 密码仅支持可打印的英文、数字和符号。中文密码请改用 7Z。")
        }
    }

    func run(_ job: ArchiveJob, onTotalBytes: (Int64) -> Void = { _ in },
             onCopyProgress: ((Int64, Int64) -> Void)? = nil,
             progress: @escaping (Double) -> Void) throws -> [URL] {
        try checkpoint()
        let creating = !job.testing && (job.converting || !job.extracting)
        guard !job.inputs.isEmpty, job.inputs.allSatisfy(\.isFileURL), job.destination.isFileURL,
              job.testing || (Self.validComponent(job.name) && !job.name.trimmingCharacters(in: .whitespaces).isEmpty) else {
            throw ArchiveFailure.message("请选择本机文件和保存目录，并填写有效名称。")
        }
        if let size = job.splitMB, creating {
            guard job.format.supportsEncryption, (1...65536).contains(size) else {
                throw ArchiveFailure.message("请选择 ZIP 或 7Z，分卷大小应为 1 到 65536 MiB。")
            }
        }
        try validatePassword(job.password, creating: creating ? job.format : nil)
        if job.converting { try validatePassword(job.sourcePassword) }
        let scopes = (job.inputs + [job.destination]).filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        progress(-1)
        // 转换的中间明文留在应用私有临时目录，只有目标压缩包在目标卷暂存和发布。
        let readOnly = job.testing && !job.inputs.contains(where: Self.needsTarPayload)
        let scratch = readOnly ? nil : try staging(in: job.testing || job.converting ? fm.temporaryDirectory : job.destination)
        defer { if let scratch { ArchiveScratch.remove(scratch) } }
        let work = scratch ?? fm.temporaryDirectory
        let result: [URL]
        if job.testing || job.extracting || job.converting {
            result = try extract(job, work, onTotalBytes, onCopyProgress, progress)
        } else {
            result = try create(job, work, onTotalBytes, progress)
        }
        progress(1)
        return result
    }

    private func create(_ job: ArchiveJob, _ work: URL, _ onTotalBytes: (Int64) -> Void,
                        _ progress: @escaping (Double) -> Void) throws -> [URL] {
        let file: URL
        do { file = try pack(job, work, onTotalBytes, progress) }
        catch ArchiveFailure.message where ((try? availableSpace(work)) ?? .max) <= Self.reserve {
            throw Self.capacityError
        }
        try checkpoint()
        if job.splitMB != nil { return try publishVolumes(try volumes(base: file), job) }
        return [try publish(file, to: job.destination, name: job.name, suffix: "." + job.format.suffix)]
    }

    static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") &&
            !name.contains("\\") && !name.contains(":") && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static let unsafeEntry = ArchiveFailure.message("存在不安全路径、链接或特殊文件。为保护原文件，本次操作已停止。")
    static let capacityError = ArchiveFailure.message("展开所需空间不足或内容超过安全上限，请更换目录或检查压缩包。")
    private static let selectionError = ArchiveFailure.message("所选项目与压缩包内容不符，可能存在重名或文件已被替换。请重新预览后再试。")

    private static func isMetadata(_ name: String) -> Bool {
        name == ".DS_Store" || name == "__MACOSX" || name.hasPrefix("._")
    }

    /// Foundation 枚举目录时会忽略部分 ._ 条目，而 7zz 会读取它们。
    /// 使用目录文件描述符逐项读取，确保校验、过滤和原地解压覆盖同一组条目。
    func forEachChild(_ directory: URL, _ visit: (URL) throws -> Void) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard let dir = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        defer { closedir(dir) }
        while true {
            try checkpoint()
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                return
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard let name else { throw Self.unsafeEntry }
            if name == "." || name == ".." { continue }
            let child = directory.appendingPathComponent(name, isDirectory: entry.pointee.d_type == DT_DIR)
            try visit(child)
        }
    }

    /// 不跟随输入或解压结果中的链接；解压后也检查实际文件类型和硬链接数。
    @discardableResult
    func inspect(_ url: URL, extracting: Bool, quarantine: Data? = nil,
                         clean: Bool = false, exclude: (String) -> Void = { _ in },
                         checkPath: (URL) throws -> Void = { _ in }) throws -> Int64 {
        var bytes: Int64 = 0
        func check(_ item: URL) throws -> Bool {
            try checkpoint()
            var info = stat()
            guard lstat(item.path, &info) == 0 else { throw ArchiveFailure.message("文件不可访问，请检查文件位置或权限。") }
            let type = info.st_mode & S_IFMT
            guard Self.validComponent(item.lastPathComponent),
                  type == S_IFDIR || (type == S_IFREG && (!extracting || info.st_nlink == 1)) else {
                throw Self.unsafeEntry
            }
            if type == S_IFREG { bytes += info.st_size }
            // 沙盒会自动为新项目设置隔离属性，并禁止应用覆盖它（EPERM）。
            // 优先保留系统提供的标记；仅在没有标记时补充源文件的隔离属性。
            if let quarantine, getxattr(item.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) <= 0 {
                let status = quarantine.withUnsafeBytes {
                    setxattr(item.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW | XATTR_CREATE)
                }
                guard status == 0 else { throw ArchiveFailure.message("无法保留下载文件的系统隔离标记。") }
            }
            return type == S_IFDIR
        }
        guard try check(url) else { return bytes }
        var pending = [url]
        while let parent = pending.popLast() {
            try forEachChild(parent) { child in
                if clean, Self.isMetadata(child.lastPathComponent) {
                    guard Self.validComponent(child.lastPathComponent) else { throw Self.unsafeEntry }
                    exclude(child.lastPathComponent)
                } else {
                    try checkPath(child)
                    if try check(child) { pending.append(child) }
                }
            }
        }
        return bytes
    }

    private func pack(_ job: ArchiveJob, _ work: URL, _ onTotalBytes: (Int64) -> Void,
                      _ progress: @escaping (Double) -> Void) throws -> URL {
        let dest = job.destination.resolvingSymlinksInPath().standardizedFileURL
        var names = Set<String>()
        var exclusions = Set<String>()
        var total: Int64 = 0
        let inputs = job.inputs.filter { !job.clean || !Self.isMetadata($0.lastPathComponent) }
        guard !inputs.isEmpty else { throw ArchiveFailure.message("过滤 Mac 附加文件后没有可打包的项目。") }
        for url in inputs {
            let input = url.resolvingSymlinksInPath().standardizedFileURL
            guard !dest.pathComponents.starts(with: input.pathComponents) else {
                throw ArchiveFailure.message("保存位置不能在待压缩的文件夹内。")
            }
            guard names.insert(url.lastPathComponent.lowercased()).inserted else {
                throw ArchiveFailure.message("所选项目存在同名文件，请先分别改名。")
            }
            total += try inspect(url, extracting: false, clean: job.clean, exclude: { exclusions.insert($0) })
        }
        onTotalBytes(total)
        try checkPackingSpace(job, bytes: UInt64(total), output: work)
        let file = work.appendingPathComponent(job.name + "." + job.format.suffix)
        let tar = work.appendingPathComponent("payload.tar")
        let filter: String?
        switch job.format {
        case .gzip: filter = "gzip"
        case .bzip2: filter = "bzip2"
        case .xz: filter = "xz"
        default: filter = nil
        }
        let isTar = !job.format.supportsEncryption
        let type = isTar ? "tar" : job.format.suffix
        var args = ["a", "-sae", "-sse", "-snl", "-mmt2", "-t" + type, "-mx\(isTar ? 0 : job.level.rawValue)"]
        if let size = job.splitMB { args.append("-v\(size)m") }
        if !exclusions.isEmpty {
            // -spd 将通配符当作普通文件名，按实际扫描到的名字构造递归排除清单。
            let list = work.appendingPathComponent("exclude.lst")
            try Data(exclusions.joined(separator: "\n").utf8).write(to: list, options: .withoutOverwriting)
            args += ["-scsUTF-8", "-xr@" + list.path]
        }
        if job.password != nil {
            args.append("-p")
            if job.format == .zip { args.append("-mem=AES256") }
            else if job.hideNames { args.append("-mhe=on") }
        }
        let output = filter == nil ? file : tar
        let paths = inputs.map(\.path)
        if paths.reduce(0, { $0 + $1.utf8.count + 1 }) > 128 * 1024 {
            // 转换平铺的大目录时，原件路径可能超过系统的命令行长度上限。
            guard paths.allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { throw Self.unsafeEntry }
            let list = work.appendingPathComponent("inputs.lst")
            try Data(paths.joined(separator: "\n").utf8).write(to: list, options: .withoutOverwriting)
            args += ["-i@" + list.path, "--", output.path]
        } else { args += ["--", output.path] + paths }
        let phase = filter == nil ? 0.98 : 0.3
        try execute(args, password: job.password, progress: { progress($0 * phase) })
        if let filter {
            progress(phase)
            try execute(["a", "-sae", "-sse", "-mmt2", "-t" + filter, "-mx\(max(1, job.level.rawValue))",
                         "--", file.path, tar.path], progress: { progress(phase + $0 * 0.68) })
        }
        // 仅含空目录的 ZIP 和仅含空数据的 7Z 可能返回成功但没有任何加密条目。
        if job.password != nil && !(job.format == .seven && job.hideNames) {
            var manifest = Manifest(available: .max)
            let format = job.splitMB == nil ? type : type + ".split"
            let first = job.splitMB == nil ? file : file.appendingPathExtension("001")
            try execute(["l", "-slt", "-ba", "-t" + format, "--", first.path], listing: true,
                        output: { try manifest.append($0) })
            try manifest.finish()
            guard manifest.encrypted else {
                throw ArchiveFailure.message("没有可加密的数据。若要保护空目录名称，请使用 7Z 并开启文件名加密。")
            }
        }
        return file
    }

    private static let incomplete = ArchiveFailure.message("分卷不完整或已损坏，请将全部分卷放在同一目录并选择 .001 文件。")

    private static func volumeNumber(_ name: String) -> Int? {
        let suffix = (name as NSString).pathExtension
        guard let n = Int(suffix), n > 0, String(format: "%03ld", n) == suffix else { return nil }
        return n
    }

    /// 只接受同一目录内同一前缀的连续数字卷。支持 999 后的四位及更长编号。
    private func volumes(base: URL) throws -> [URL] {
        let folder = base.deletingLastPathComponent()
        let prefix = base.lastPathComponent + "."
        var parts: [(Int, URL)] = []
        try forEachChild(folder) { file in
            let name = file.lastPathComponent
            guard name.hasPrefix(prefix), (name as NSString).deletingPathExtension == base.lastPathComponent,
                  let number = Self.volumeNumber(name) else { return }
            parts.append((number, file))
        }
        parts.sort { $0.0 < $1.0 }
        guard !parts.isEmpty, parts.enumerated().allSatisfy({ $0.offset + 1 == $0.element.0 })
        else { throw Self.incomplete }
        return parts.map(\.1)
    }

    /// 将清单检查与提取绑定到同一份内容。优先使用同卷写时复制，其他卷逐块复制。
    private func snapshot(_ version: ArchiveFileVersion, to copy: URL,
                          beforeCopy: () throws -> Void, copied: (Int64) -> Void) throws {
        let source = version.file
        var s = stat()
        if clone(source, copy) {
            guard lstat(copy.path, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG, s.st_size == version.size
            else { throw Self.unsafeEntry }
            return
        }
        try beforeCopy()
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ArchiveFailure.message("无法打开压缩包。") }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        guard fstat(fd, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else { throw Self.unsafeEntry }
        try Data().write(to: copy, options: .withoutOverwriting)
        let out = try FileHandle(forWritingTo: copy)
        defer { try? out.close() }
        var count: Int64 = 0
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
            try checkpoint()
            guard data.count <= version.size - count else { throw Self.changedSource }
            try out.write(contentsOf: data)
            count += Int64(data.count)
            copied(count)
        }
        guard count == version.size else { throw Self.changedSource }
    }

    private static let changedSource = ArchiveFailure.message("复制期间原文件发生变化，请重新选择压缩包。")
    private static let reserve: UInt64 = 16 * 1024 * 1024
    private static let expansionLimit: UInt64 = 256 * 1024 * 1024 * 1024

    private static func freeSpace(_ directory: URL) throws -> UInt64 {
        let space = try FileManager.default.attributesOfFileSystem(forPath: directory.path)[.systemFreeSize] as? NSNumber
        guard let space else { throw capacityError }
        return space.uint64Value
    }

    private func writableBytes(_ directory: URL) throws -> UInt64 {
        let bytes = try availableSpace(directory)
        guard bytes > Self.reserve else { throw Self.capacityError }
        return bytes - Self.reserve
    }

    func capacity(_ work: URL) throws -> UInt64 {
        min(try writableBytes(work), Self.expansionLimit)
    }

    /// 未压缩 TAR 与仅存储的输出至少要容纳输入数据。压缩率事先未知，仅提示估计值。
    private func checkPackingSpace(_ job: ArchiveJob, bytes: UInt64, output: URL, pending: UInt64 = 0,
                                   beforeCleanup: Bool = false) throws {
        let available = try writableBytes(output)
        let intermediate = [.gzip, .bzip2, .xz].contains(job.format) ? bytes : 0
        let stored = job.format == .tar || (job.format.supportsEncryption && job.level == .store)
        let required = pending + intermediate + (stored ? bytes : 0)
        // 转换时过滤 Mac 附加文件可能显著减少重打包数据，过滤前只将展开内容作为硬下限。
        guard (beforeCleanup ? pending : required) <= available else { throw Self.capacityError }
        let estimate = pending + intermediate + bytes
        if estimate > available {
            let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: estimate), countStyle: .file)
            onSpaceWarning?("按未压缩大小估算约需 \(size)，剩余空间可能不足。实际占用取决于压缩率。")
        }
    }

    private struct PreparedInput {
        var options: [String]
        let quarantine: Data?
        let fallback: [String]?
        let versions: [ArchiveFileVersion]
        var filter: String?
        var stream: (file: URL, member: ArchiveMember)?
        var retryCopy: ArchiveSnapshotCache.Copy?
    }

    private func prepare(_ source: URL, in work: URL, snapshotting: Bool,
                         onTotalBytes: (Int64) -> Void, onCopyProgress: ((Int64, Int64) -> Void)? = nil,
                         cacheParent: URL? = nil, exporting: MemberExport? = nil,
                         beforeCopy: () throws -> Void = {}) throws -> PreparedInput {
        try checkpoint()
        let split = source.pathExtension == "001"
        let ext = (split ? source.deletingPathExtension() : source).pathExtension.lowercased()
        guard !split || ext == "7z" || ext == "zip" else { throw Self.incomplete }
        let sources = split ? try volumes(base: source.deletingPathExtension()) : [source]
        var total: Int64 = 0
        let versions = try sources.map { file in
            try checkpoint()
            let part = try ArchiveFileVersion(file)
            guard part.size <= Int64.max - total else { throw Self.capacityError }
            total += part.size
            return part
        }
        if let exporting, versions != exporting.info.versions { throw Self.selectionError }
        onTotalBytes(total)
        try checkpoint()
        var retryCopy: ArchiveSnapshotCache.Copy?
        var reused = false
        if let cacheParent, let snapshots {
            if let previous = snapshots.take(), previous.matches(versions, in: cacheParent) {
                retryCopy = previous
                reused = true
            } else {
                retryCopy = try ArchiveSnapshotCache.Copy(parent: cacheParent, sources: versions)
            }
        }
        let directory = retryCopy?.folder ?? work
        let copy = snapshotting ? directory.appendingPathComponent(split ? "source.\(ext).001" : "source") : source
        var quarantine: Data?
        if snapshotting {
            var completed: Int64 = 0
            var started = false
            var lastReport = 0.0
            var targets = [URL]()
            for part in versions {
                try checkpoint()
                if quarantine == nil { quarantine = try quarantineData(part.file) }
                if reused { continue }
                let target = split ? copy.deletingPathExtension().appendingPathExtension(part.file.pathExtension) : copy
                try snapshot(part, to: target, beforeCopy: {
                    guard !started else { return }
                    // 同卷克隆几乎不占新空间。仅当必须真正复制时才预检口令和复制预算。
                    try beforeCopy()
                    guard try writableBytes(directory) >= UInt64(total - completed) else { throw Self.capacityError }
                    started = true
                    lastReport = ProcessInfo.processInfo.systemUptime
                    onCopyProgress?(completed, total)
                    try checkpoint()
                }, copied: { count in
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastReport >= 0.1 && completed + count < total {
                        onCopyProgress?(completed + count, total)
                        lastReport = now
                    }
                })
                completed += part.size
                targets.append(target)
            }
            if started { onCopyProgress?(total, total) }
            try checkpoint()
            if !reused {
                for part in versions {
                    guard try ArchiveFileVersion(part.file) == part else { throw Self.changedSource }
                }
                try retryCopy?.seal(targets)
            }
        }
        let input = try FileHandle(forReadingFrom: copy)
        defer { try? input.close() }
        let header = try input.read(upToCount: 8) ?? Data()
        var archive = copy
        let kind: String
        var flags: [String] = []
        var fallback: String?
        var compression: String?
        switch ext {
        case "zip", "7z": kind = split ? ext + ".split" : ext
        case "rar": kind = header.starts(with: [82, 97, 114, 33, 26, 7, 1]) ? "rar5" : "rar"
        case "iso":
            kind = "iso"
            fallback = "udf"
        case "dmg":
            // 只解析映像中的文件系统，绝不把分区或引导扇区当成用户文件。
            if header.starts(with: Data("encrcdsa".utf8)) {
                throw ArchiveFailure.message("请先在磁盘映像页解锁并挂载此映像。")
            }
            let length = try input.seekToEnd()
            if length >= 512 { try input.seek(toOffset: length - 512) }
            let udif = try input.read(upToCount: 4) == Data("koly".utf8)
            kind = udif ? "hfs.dmg" : "hfs"
            fallback = udif ? "apfs.dmg" : "apfs"
            flags = ["-xr!.HFS+ Private Directory Data\r", "-xr![HFS+ Private Data]"]
        case "tar": kind = "tar"
        case "gz", "gzip", "tgz", "bz2", "bz", "tbz2", "tbz", "xz", "txz":
            kind = "tar"
            let filename = source.lastPathComponent
            let tar = Self.needsTarPayload(source)
            let stem = String(filename.dropLast(ext.count + 1))
            guard tar || Self.validComponent(stem) else { throw Self.unsafeEntry }
            let filter = ext.hasSuffix("gz") || ext == "gzip" ? "gzip" : (ext.hasSuffix("xz") ? "xz" : "bzip2")
            compression = filter.uppercased()
            // 忽略压缩流头内的路径。预览和测试单文件流时仅校验并计数，不落地明文。
            archive = work.appendingPathComponent(tar ? "payload.tar" : "payload")
            var out: FileHandle?
            if tar || snapshotting {
                try Data().write(to: archive, options: .withoutOverwriting)
                out = try FileHandle(forWritingTo: archive)
            }
            defer { try? out?.close() }
            var budget = out == nil ? Self.expansionLimit : try capacity(work)
            if !tar, exporting?.preview == true { budget = min(budget, UInt64(Self.previewLimit)) }
            var remaining = budget
            try execute(["x", "-so", "-t" + filter, "--", copy.path], output: { data in
                guard data.count <= remaining else { throw Self.capacityError }
                remaining -= UInt64(data.count)
                try out?.write(contentsOf: data)
            })
            if !tar {
                let member = ArchiveMember(path: stem, isDirectory: false, size: Int64(budget - remaining))
                return PreparedInput(options: [], quarantine: quarantine, fallback: nil, versions: versions,
                                     filter: compression, stream: (archive, member))
            }
        default: throw ArchiveFailure.message("不支持此文件格式。")
        }
        return PreparedInput(options: flags + ["-t" + kind, "--", archive.path], quarantine: quarantine,
                             fallback: fallback.map { ["-t" + $0, "--", archive.path] }, versions: versions,
                             filter: compression, retryCopy: retryCopy)
    }

    private func readManifest(_ input: inout PreparedInput, password: String?, available: UInt64,
                              collect: Bool) throws -> Manifest {
        if let stream = input.stream { return Manifest(stream: stream.member) }
        var manifest = Manifest(available: available, collect: collect)
        func read(_ options: [String]) throws {
            try execute(["l", "-slt", "-ba"] + options, password: password, listing: true,
                        output: { try manifest.append($0) })
        }
        do {
            try read(input.options)
        } catch ArchiveFailure.message where input.fallback != nil && manifest.entries == 0 {
            // 仅在第一种文件系统未解析出任何项目时尝试另一种。后续提取始终使用同一格式。
            guard let options = input.fallback else { throw Self.unsafeEntry }
            manifest = Manifest(available: available, collect: collect)
            try read(options)
            input.options = options
        }
        try manifest.finish()
        return manifest
    }

    private func extract(_ job: ArchiveJob, _ work: URL, _ onTotalBytes: (Int64) -> Void,
                         _ onCopyProgress: ((Int64, Int64) -> Void)?,
                         _ progress: @escaping (Double) -> Void, exporting: MemberExport? = nil) throws -> [URL] {
        guard job.inputs.count == 1, let source = job.inputs.first else {
            throw ArchiveFailure.message("请一次选择一个压缩包。")
        }
        let password = job.converting ? job.sourcePassword : job.password
        let selection = job.testing || job.converting ? nil : job.selectedPaths
        let ext = (source.pathExtension == "001" ? source.deletingPathExtension() : source).pathExtension.lowercased()
        let canEncrypt = ["zip", "7z", "rar"].contains(ext)
        let keepCopy = canEncrypt && !job.testing && password != nil && snapshots != nil
        let parent = job.converting ? fm.temporaryDirectory : job.destination
        var input = try prepare(source, in: work, snapshotting: !job.testing, onTotalBytes: onTotalBytes,
                                onCopyProgress: onCopyProgress, cacheParent: keepCopy ? parent : nil, exporting: exporting) {
            guard canEncrypt, password == nil else { return }
            // 源文件清单仅用于提前提示密码，不代替快照上的完整检查。
            var probe = try prepare(source, in: work, snapshotting: false, onTotalBytes: { _ in })
            let index = try readManifest(&probe, password: nil, available: .max, collect: selection != nil)
            if index.encrypted {
                if let selection, try !index.selection(selection, available: .max).encrypted { return }
                throw ArchiveFailure.password
            }
        }
        do {
            return try unpack(job, work, &input, password: password, selection: selection,
                              exporting: exporting, progress: progress)
        } catch ArchiveFailure.password {
            try lock.withLock {
                if stopped { throw ArchiveFailure.cancelled }
                if let copy = input.retryCopy { snapshots?.store(copy) }
            }
            throw ArchiveFailure.password
        }
    }

    private func unpack(_ job: ArchiveJob, _ work: URL, _ input: inout PreparedInput, password: String?,
                        selection: [String]?, exporting: MemberExport?, progress: @escaping (Double) -> Void) throws -> [URL] {
        // 单文件流已逐块扣减容量，后续仅在同一暂存目录内移动，不再复制内容。
        let available = !job.testing && input.stream == nil ? try capacity(work) : UInt64.max
        let manifest = try readManifest(&input, password: password,
                                        available: job.testing || selection != nil ? .max : available,
                                        collect: selection != nil)
        if job.testing {
            if manifest.encrypted && password == nil { throw ArchiveFailure.password }
            if input.stream == nil {
                try execute(["t"] + input.options, password: password, progress: progress)
            }
            return []
        }
        var include = [String]()
        var expected: Set<String>?
        if let selection {
            let limit = exporting?.preview == true ? min(available, UInt64(Self.previewLimit)) : available
            let selected = try manifest.selection(selection, available: limit, exact: exporting?.member)
            if selected.encrypted && password == nil { throw ArchiveFailure.password }
            if input.stream == nil {
                let list = work.appendingPathComponent("selection.lst")
                try Data(selected.names.joined(separator: "\n").utf8).write(to: list, options: .withoutOverwriting)
                include = ["-ssc", "-scsUTF-8", "-i@" + list.path]
            }
            expected = selected.expected
        } else if manifest.encrypted && password == nil { throw ArchiveFailure.password }
        if job.converting {
            let expanded = input.stream.map { UInt64($0.member.size) } ?? (available - manifest.available)
            var from = stat(), to = stat()
            let sameVolume = stat(work.path, &from) == 0 && stat(job.destination.path, &to) == 0 && from.st_dev == to.st_dev
            try checkPackingSpace(job, bytes: expanded, output: job.destination,
                                  pending: sameVolume && input.stream == nil ? expanded : 0, beforeCleanup: job.clean)
        }
        let output = work.appendingPathComponent("result", isDirectory: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        let fraction = job.converting ? 0.45 : 0.98
        if let stream = input.stream {
            try fm.moveItem(at: stream.file, to: output.appendingPathComponent(stream.member.path, isDirectory: false))
        } else {
            // 排除归档中的备用数据流，避免 HFS+ 元数据被写成清单以外的额外文件。
            try execute(["x", "-snld0", "-snl-", "-snh-", "-sns-", "-aou", "-o" + output.path] + include + input.options,
                        password: password, progress: { progress($0 * fraction) })
        }
        let depth = output.pathComponents.count
        var exportedRoot: URL?
        let actual = try inspect(output, extracting: true, quarantine: input.quarantine, checkPath: { child in
            if expected != nil {
                let path = child.pathComponents.dropFirst(depth).joined(separator: "/")
                guard expected?.remove(path) != nil else { throw Self.selectionError }
                if path == exporting?.member.path { exportedRoot = child }
            }
        })
        guard expected?.isEmpty != false else { throw Self.selectionError }
        try checkpoint()
        if let exporting {
            var st = stat()
            let member = exporting.member
            guard let exportedRoot, lstat(exportedRoot.path, &st) == 0,
                  st.st_mode & S_IFMT == (member.isDirectory ? S_IFDIR : S_IFREG),
                  member.isDirectory || actual == member.size else { throw Self.selectionError }
            try verifySource(exporting.info)
            return [try publishExact(exportedRoot, to: exporting.target)]
        }
        if job.converting {
            // 转换在当前任务的私有目录完成，明文只在中间目录短暂停留。
            var entries = [URL]()
            try forEachChild(output) { entries.append($0) }
            guard !entries.isEmpty else { throw ArchiveFailure.message("压缩包中没有可转换的项目。") }
            let repack = ArchiveJob(inputs: entries, destination: job.destination, format: job.format, level: job.level,
                                    name: job.name, password: job.password, hideNames: job.hideNames, extracting: false,
                                    here: false, splitMB: job.splitMB, clean: job.clean)
            let stage = try staging(in: job.destination)
            defer { ArchiveScratch.remove(stage) }
            progress(fraction)
            return try create(repack, stage, { _ in }, { progress(fraction + $0 * (1 - fraction)) })
        }
        if !job.here && !job.smart { return [try publish(output, to: job.destination, name: job.name)] }
        var children: [URL] = []
        try forEachChild(output) { children.append($0) }
        if !job.here {
            // 只消除同名的单层目录，异名目录、单个文件和包含兄弟项目的包保留原有结构。
            if children.count == 1, let child = children.first, child.hasDirectoryPath,
               child.lastPathComponent == job.name {
                return [try publish(child, to: job.destination, name: job.name)]
            }
            return [try publish(output, to: job.destination, name: job.name)]
        }
        guard !children.isEmpty else { throw ArchiveFailure.message("压缩包为空。") }
        var moved: [(Original, URL)] = []
        do {
            for child in children {
                try checkpoint()
                let name = child.lastPathComponent
                let stem = child.hasDirectoryPath ? name : (name as NSString).deletingPathExtension
                let original = try Original(child)
                let final = try publish(child, to: job.destination, name: stem, suffix: String(name.dropFirst(stem.count)))
                moved.append((original, final))
            }
            return moved.map { $0.1 }
        } catch {
            try rollback(moved)
            throw error
        }
    }

    /// 多项发布失败时只回收本次移出的对象，避免误移其他进程替换的同名文件。
    private struct Original {
        let url: URL
        let device: dev_t
        let inode: ino_t

        init(_ url: URL) throws {
            self.url = url
            var s = stat()
            guard lstat(url.path, &s) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            device = s.st_dev
            inode = s.st_ino
        }

        func recover(from target: URL) -> Bool {
            var s = stat()
            guard lstat(target.path, &s) == 0, s.st_dev == device, s.st_ino == inode else { return false }
            return renamex_np(target.path, url.path, UInt32(RENAME_EXCL)) == 0
        }
    }

    private func rollback(_ moved: [(Original, URL)]) throws {
        var complete = true
        for (original, final) in moved.reversed() {
            if !original.recover(from: final) { complete = false }
        }
        if !complete { throw ArchiveFailure.message("部分输出已被移动或替换，无法完整回收，请检查保存目录。") }
    }

    func quarantineData(_ source: URL) throws -> Data? {
        let attr = "com.apple.quarantine"
        let length = getxattr(source.path, attr, nil, 0, 0, XATTR_NOFOLLOW)
        guard length > 0 else { return nil }
        var data = Data(count: length)
        guard data.withUnsafeMutableBytes({ getxattr(source.path, attr, $0.baseAddress, length, 0, XATTR_NOFOLLOW) }) == length else {
            throw ArchiveFailure.message("无法读取下载文件的系统隔离标记。")
        }
        return data
    }

    /// 任一同名旧分卷都保留。逆序发布，以 .001 作为整套分卷可用的入口。
    private func publishVolumes(_ parts: [URL], _ job: ArchiveJob) throws -> [URL] {
        var used = Set<String>()
        try forEachChild(job.destination) { file in
            if Self.volumeNumber(file.lastPathComponent) != nil {
                used.insert(file.deletingPathExtension().lastPathComponent.lowercased())
            }
        }
        var attempt = 0
        while true {
            try checkpoint()
            attempt += 1
            let name = job.name + (attempt == 1 ? "" : " \(attempt)") + "." + job.format.suffix
            if used.contains(name.lowercased()) { continue }
            var moved: [(Original, URL)] = []
            do {
                for part in parts.reversed() {
                    try checkpoint()
                    let target = job.destination.appendingPathComponent(name + "." + part.pathExtension, isDirectory: false)
                    let original = try Original(part)
                    guard renamex_np(part.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    moved.append((original, target))
                }
                return moved.reversed().map(\.1)
            } catch {
                try rollback(moved)
                let reason = error as NSError
                if reason.domain != NSPOSIXErrorDomain || ![Int(EEXIST), Int(ENOTEMPTY)].contains(reason.code) {
                    throw error
                }
            }
        }
    }

    /// 完成后才公开产物。排他重命名也能处理其他任务同时创建和已存在的悬空链接。
    func publish(_ source: URL, to parent: URL, name: String, suffix: String = "") throws -> URL {
        var n = 1
        while true {
            try checkpoint()
            let target = parent.appendingPathComponent(name + (n == 1 ? "" : " \(n)") + suffix,
                                                        isDirectory: source.hasDirectoryPath)
            if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            let code = errno
            guard code == EEXIST || code == ENOTEMPTY else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            n += 1
        }
    }

    /// 分行读取技术清单，限制单行内存，始终扫描全部条目，不仅检查第一个文件。
    private struct Manifest {
        var available: UInt64
        private(set) var encrypted = false
        private(set) var methods = Set<String>()
        private var pending = Data()
        private(set) var entries = 0
        private let collect: Bool
        private var raw = ""
        private var path = ""
        private var directory = false
        private var protected = false
        private var size: Int64 = 0
        private var records = [(raw: String, member: ArchiveMember)]()
        private var pathBytes = 0

        init(available: UInt64, collect: Bool = false) {
            self.available = available
            self.collect = collect
        }

        init(stream: ArchiveMember) {
            self.init(available: 0, collect: true)
            entries = 1
            records = [(stream.path, stream)]
        }

        mutating func append(_ data: Data) throws {
            pending.append(data)
            while let end = pending.firstIndex(of: 10) {
                try parse(String(decoding: pending[..<end], as: UTF8.self))
                pending.removeSubrange(...end)
            }
            if pending.count > 64 * 1024 { throw unsafeEntry }
        }
        mutating func finish() throws {
            if !pending.isEmpty { try parse(String(decoding: pending, as: UTF8.self)) }
            flush()
            guard entries > 0 else { throw ArchiveFailure.message("未找到可解压的文件。") }
        }

        private mutating func flush() {
            if collect && !path.isEmpty {
                let member = ArchiveMember(path: path, isDirectory: directory, size: size, encrypted: protected)
                records.append((raw, member))
            }
            directory = false
            protected = false
            size = 0
            path = ""
        }

        private mutating func parse(_ line: String) throws {
            if line.hasPrefix("Path = ") {
                flush()
                entries += 1
                let name = line.dropFirst(7)
                let parts = name.split(separator: "/").filter { $0 != "." }
                guard entries <= 200_000, !name.hasPrefix("/"), !parts.isEmpty, parts.count <= 256,
                      parts.allSatisfy({ validComponent(String($0)) }) else {
                    if entries <= 200_000 && (name == "." || name == "./") { return }
                    throw unsafeEntry
                }
                if collect {
                    pathBytes += name.utf8.count
                    guard pathBytes <= 32 * 1024 * 1024 else { throw capacityError }
                    raw = String(name)
                    path = parts.joined(separator: "/")
                }
            } else if line.hasPrefix("Symbolic Link = ") || line.hasPrefix("Hard Link = ") {
                if !line.hasSuffix(" = ") { throw unsafeEntry }
            } else if line.hasPrefix("Attributes = ") || line.hasPrefix("Mode = ") {
                if line.hasPrefix("Attributes = D") { directory = true }
                for token in line.split(separator: " ") where token.count >= 10 {
                    if let type = token.first, "lbcps".contains(type) { throw unsafeEntry }
                    if token.first == "d" { directory = true }
                }
            } else if line == "Folder = +" {
                directory = true
            } else if line == "Alternate Stream = +" {
                throw unsafeEntry
            } else if line.hasPrefix("Size = ") {
                if line == "Size = " && directory { return }
                guard let bytes = Int64(line.dropFirst(7)), bytes >= 0, UInt64(bytes) <= available else { throw capacityError }
                size = bytes
                available -= UInt64(bytes)
            } else if line == "Encrypted = +" {
                encrypted = true
                protected = true
            } else if collect, !directory, line.hasPrefix("Method = "), methods.count < 32 {
                let method = line.dropFirst(9).trimmingCharacters(in: .whitespaces)
                if !method.isEmpty, method.utf8.count <= 128, method.rangeOfCharacter(from: .controlCharacters) == nil {
                    methods.insert(method)
                }
            }
        }

        /// 部分归档只列出文件，父目录需要从路径推导。拒绝同一路径对应不同文件或类型的歧义。
        func members() throws -> [ArchiveMember] {
            var seen = [String: Bool]()
            var result = [ArchiveMember]()
            var bytes = 0
            func add(_ item: ArchiveMember) throws {
                if let wasFolder = seen[item.path] {
                    guard wasFolder && item.isDirectory else { throw selectionError }
                    return
                }
                bytes += item.path.utf8.count
                guard seen.count < 200_000, bytes <= 64 * 1024 * 1024 else { throw capacityError }
                seen[item.path] = item.isDirectory
                result.append(item)
            }
            for (_, item) in records {
                var parent = ""
                for component in item.path.split(separator: "/").dropLast() {
                    if !parent.isEmpty { parent += "/" }
                    parent += component
                    try add(ArchiveMember(path: parent, isDirectory: true, size: 0))
                }
                try add(item)
            }
            guard !result.isEmpty else { throw ArchiveFailure.message("压缩包内没有可预览的项目。") }
            return result
        }

        // 只把经过复核的原始条目名写进 7zz 包含清单。-spd 禁用通配符，-ssc 区分大小写。
        func selection(_ paths: [String], available: UInt64, exact: ArchiveMember? = nil) throws
            -> (names: [String], expected: Set<String>, encrypted: Bool) {
            let selected = Set(paths)
            guard !selected.isEmpty else { throw ArchiveFailure.message("请至少选择一项要解压的内容。") }
            let tree = try members()
            guard selected.isSubset(of: Set(tree.map(\.path))) else { throw selectionError }
            if let exact {
                guard paths == [exact.path], tree.contains(exact) else { throw selectionError }
                var directories = Set<String>()
                for record in records where record.member.isDirectory {
                    guard directories.insert(record.member.path).inserted else { throw selectionError }
                }
            }
            var included = Set<String>()
            var expected = Set<String>()
            var needsPassword = false
            var remaining = available
            for item in tree {
                let parent = item.path.lastIndex(of: "/").map { String(item.path[..<$0]) }
                guard selected.contains(item.path) || parent.map(included.contains) == true else { continue }
                guard UInt64(item.size) <= remaining else { throw capacityError }
                remaining -= UInt64(item.size)
                included.insert(item.path)
                needsPassword = needsPassword || item.encrypted
                var path = item.path
                while expected.insert(path).inserted, let index = path.lastIndex(of: "/") {
                    path.removeSubrange(index...)
                }
            }
            let names = records.compactMap { included.contains($0.member.path) ? $0.raw : nil }
            guard !names.isEmpty else { throw selectionError }
            return (names, expected, needsPassword)
        }
    }

    private func execute(_ args: [String], password: String? = nil, listing: Bool = false,
                         output: ((Data) throws -> Void)? = nil, progress: ((Double) -> Void)? = nil) throws {
        try checkpoint()
        let proc = Process(), stdin = Pipe(), stdout = Pipe()
        proc.executableURL = executable
        proc.currentDirectoryURL = executable.deletingLastPathComponent()
        proc.environment = ["LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        let stream = output != nil && !listing
        proc.arguments = [args[0], "-spd", "-sccUTF-8"] +
            (listing ? ["-bd"] : ["-bso0", stream ? "-bsp0" : "-bsp1"]) + args.dropFirst()
        proc.standardInput = stdin.fileHandleForReading
        proc.standardOutput = stdout
        proc.standardError = stream ? FileHandle.nullDevice : stdout
        // 密码长度有上限，可在启动前写入并关闭，不等待交互提示，不会向进程列表泄露密码。
        if let password { try stdin.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8)) }
        try stdin.fileHandleForWriting.close()
        try lock.withLock {
            try waitUntilReady()
            try proc.run()
            child = proc
        }
        defer { lock.withLock { child = nil; suspended = false } }
        var tail = Data(), passwordMentioned = false
        let reader = stdout.fileHandleForReading
        do {
            while true {
                try checkpoint()
                let bytes = reader.availableData
                if bytes.isEmpty { break }
                try output?(bytes)
                if stream { continue }
                let chunk = tail + bytes
                tail = Data(chunk.suffix(64))
                let text = String(decoding: chunk, as: UTF8.self)
                if text.contains("Wrong password") || text.contains("Enter password:") && password == nil {
                    passwordMentioned = true
                }
                if let progress, let i = text.lastIndex(of: "%"),
                   let value = Int(text[..<i].suffix(3).trimmingCharacters(in: .whitespaces)),
                   (0...100).contains(value) { progress(Double(value) / 100) }
            }
        } catch {
            lock.withLock {
                wake()
                if proc.isRunning { proc.terminate() }
                child = nil
            }
            try? reader.close()
            proc.waitUntilExit()
            throw error
        }
        proc.waitUntilExit()
        try checkpoint()
        guard proc.terminationStatus == 0 else {
            if passwordMentioned { throw ArchiveFailure.password }
            if args.contains("-tzip.split") || args.contains("-t7z.split") { throw Self.incomplete }
            throw ArchiveFailure.message("无法完成归档操作，请检查文件完整性、格式、读写权限和剩余空间。")
        }
    }
}
