import Foundation
import Darwin

/// 每个任务一个实例。后台工作、暂停、恢复及取消共享的状态由同一把条件锁保护。
/// 密码只经匿名管道交给内置引擎。
final class ArchiveEngine: @unchecked Sendable {
    static let creationPasswordLimit = 99
    static let extractionPasswordLimit = 512

    private let executable: URL
    private let fm = FileManager.default
    private let lock = NSCondition()
    private var stopped = false
    private var paused = false
    private var suspended = false
    private var child: Process?

    init(executable: URL) { self.executable = executable }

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
    }

    private func waitUntilReady() throws {
        while paused && !stopped { lock.wait() }
        if stopped { throw ArchiveFailure.cancelled }
    }

    private func checkpoint() throws {
        try lock.withLock { try waitUntilReady() }
    }

    func run(_ job: ArchiveJob, onTotalBytes: (Int64) -> Void = { _ in },
             progress: @escaping (Double) -> Void) throws -> [URL] {
        try checkpoint()
        guard !job.inputs.isEmpty, job.inputs.allSatisfy(\.isFileURL), job.destination.isFileURL,
              Self.validComponent(job.name), !job.name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ArchiveFailure.message("请选择本机文件和保存目录，并填写有效名称。")
        }
        if let size = job.splitMB, !job.extracting {
            guard job.format.supportsEncryption, (1...65536).contains(size) else {
                throw ArchiveFailure.message("请选择 ZIP 或 7Z，分卷大小应为 1 到 65536 MiB。")
            }
        }
        if let password = job.password {
            let limit = job.extracting ? Self.extractionPasswordLimit : Self.creationPasswordLimit
            guard !password.isEmpty, password.utf16.count <= limit,
                  password.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw ArchiveFailure.message("请检查密码长度，密码中不能包含换行或控制字符。")
            }
            if !job.extracting {
                guard job.format.supportsEncryption else {
                    throw ArchiveFailure.message("此格式无法使用密码保护，请改用 ZIP 或 7Z。")
                }
                if job.format == .zip && !password.utf8.allSatisfy({ (32...126).contains($0) }) {
                    throw ArchiveFailure.message("ZIP 密码仅支持可打印的英文、数字和符号。中文密码请改用 7Z。")
                }
            }
        }
        let scopes = (job.inputs + [job.destination]).filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        progress(-1)
        let work = job.destination.appendingPathComponent(".MacRight-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let result: [URL]
        if job.extracting {
            result = try extract(job, work, onTotalBytes, progress)
        } else {
            let file = try pack(job, work, onTotalBytes, progress)
            try checkpoint()
            if job.splitMB != nil {
                result = try publishVolumes(try volumes(base: file), job)
            } else {
                result = [try publish(file, to: job.destination, name: job.name, suffix: "." + job.format.suffix)]
            }
        }
        progress(1)
        return result
    }

    private static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") &&
            !name.contains("\\") && !name.contains(":") && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static let unsafeEntry = ArchiveFailure.message("存在不安全路径、链接或特殊文件。为保护原文件，本次操作已停止。")
    private static let capacityError = ArchiveFailure.message("展开所需空间不足或内容超过安全上限，请更换目录或检查压缩包。")

    private static func isMetadata(_ name: String) -> Bool {
        name == ".DS_Store" || name == "__MACOSX" || name.hasPrefix("._")
    }

    /// Foundation 枚举目录时会忽略部分 ._ 条目，而 7zz 会读取它们。
    /// 使用目录文件描述符逐项读取，确保校验、过滤和原地解压覆盖同一组条目。
    private func forEachChild(_ directory: URL, _ visit: (URL) throws -> Void) throws {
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
    private func inspect(_ url: URL, extracting: Bool, quarantine: Data? = nil,
                         clean: Bool = false, exclude: (String) -> Void = { _ in }) throws -> Int64 {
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
                } else if try check(child) { pending.append(child) }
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
            total += try inspect(url, extracting: false, clean: job.clean) { exclusions.insert($0) }
        }
        onTotalBytes(total)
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
        args += ["--", (filter == nil ? file : tar).path] + inputs.map(\.path)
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
    private func snapshot(_ source: URL, to copy: URL) throws -> Int64 {
        var s = stat()
        guard lstat(source.path, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else { throw Self.unsafeEntry }
        if clonefile(source.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            guard lstat(copy.path, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else { throw Self.unsafeEntry }
            return s.st_size
        }
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ArchiveFailure.message("无法打开压缩包。") }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        guard fstat(fd, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else { throw Self.unsafeEntry }
        try Data().write(to: copy, options: .withoutOverwriting)
        let out = try FileHandle(forWritingTo: copy)
        defer { try? out.close() }
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
            try checkpoint()
            try out.write(contentsOf: data)
        }
        return s.st_size
    }

    private func capacity(_ work: URL) throws -> UInt64 {
        let space = try fm.attributesOfFileSystem(forPath: work.path)[.systemFreeSize] as? NSNumber
        let reserve: UInt64 = 16 * 1024 * 1024
        guard let bytes = space?.uint64Value, bytes > reserve else { throw Self.capacityError }
        return min(bytes - reserve, 256 * 1024 * 1024 * 1024)
    }

    private func extract(_ job: ArchiveJob, _ work: URL, _ onTotalBytes: (Int64) -> Void,
                         _ progress: @escaping (Double) -> Void) throws -> [URL] {
        guard job.inputs.count == 1, let source = job.inputs.first else {
            throw ArchiveFailure.message("请一次选择一个压缩包。")
        }
        let split = source.pathExtension == "001"
        let ext = (split ? source.deletingPathExtension() : source).pathExtension.lowercased()
        guard !split || ext == "7z" || ext == "zip" else { throw Self.incomplete }
        let sources = split ? try volumes(base: source.deletingPathExtension()) : [source]
        let copy = work.appendingPathComponent(split ? "source.\(ext).001" : "source")
        let output = work.appendingPathComponent("result", isDirectory: true)
        var total: Int64 = 0
        var quarantine: Data?
        for part in sources {
            try checkpoint()
            let target = split ? copy.deletingPathExtension().appendingPathExtension(part.pathExtension) : copy
            total += try snapshot(part, to: target)
            if quarantine == nil { quarantine = try quarantineData(part) }
        }
        onTotalBytes(total)
        let input = try FileHandle(forReadingFrom: copy)
        defer { try? input.close() }
        let header = try input.read(upToCount: 8) ?? Data()
        var archive = copy
        let kind: String
        switch ext {
        case "zip", "7z": kind = split ? ext + ".split" : ext
        case "rar": kind = header.starts(with: [82, 97, 114, 33, 26, 7, 1]) ? "rar5" : "rar"
        case "tar": kind = "tar"
        case "gz", "tgz", "bz2", "tbz2", "tbz", "xz", "txz":
            kind = "tar"
            let filter = ext.hasSuffix("gz") ? "gzip" : (ext.hasSuffix("xz") ? "xz" : "bzip2")
            archive = work.appendingPathComponent("payload.tar")
            // 外层仅允许单一压缩流，忽略流中声明的文件名，按实际写出字节数限制空间。
            try Data().write(to: archive, options: .withoutOverwriting)
            let out = try FileHandle(forWritingTo: archive)
            defer { try? out.close() }
            var remaining = try capacity(work)
            try execute(["x", "-so", "-t" + filter, "--", copy.path], output: { data in
                guard data.count <= remaining else { throw Self.capacityError }
                remaining -= UInt64(data.count)
                try out.write(contentsOf: data)
            })
        default: throw ArchiveFailure.message("不支持此文件格式。")
        }
        let options = ["-t" + kind, "--", archive.path]
        var manifest = Manifest(available: try capacity(work))
        try execute(["l", "-slt", "-ba"] + options, password: job.password, listing: true,
                    output: { try manifest.append($0) })
        try manifest.finish()
        if manifest.encrypted && job.password == nil { throw ArchiveFailure.password }
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        try execute(["x", "-snld0", "-snl-", "-snh-", "-aou", "-o" + output.path] + options,
                    password: job.password, progress: { progress($0 * 0.98) })
        try inspect(output, extracting: true, quarantine: quarantine)
        try checkpoint()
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

    private func quarantineData(_ source: URL) throws -> Data? {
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
    private func publish(_ source: URL, to parent: URL, name: String, suffix: String = "") throws -> URL {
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
        private var pending = Data()
        private var entries = 0
        init(available: UInt64) { self.available = available }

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
            guard entries > 0 else { throw ArchiveFailure.message("未找到可解压的文件。") }
        }
        private mutating func parse(_ line: String) throws {
            if line.hasPrefix("Path = ") {
                entries += 1
                let name = line.dropFirst(7)
                let parts = name.split(separator: "/")
                guard entries <= 200_000, !name.hasPrefix("/"), !parts.isEmpty, parts.count <= 256,
                      parts.allSatisfy({ $0 == "." || validComponent(String($0)) }) else { throw unsafeEntry }
            } else if line.hasPrefix("Symbolic Link = ") || line.hasPrefix("Hard Link = ") {
                if !line.hasSuffix(" = ") { throw unsafeEntry }
            } else if line.hasPrefix("Attributes = ") || line.hasPrefix("Mode = ") {
                for token in line.split(separator: " ") where token.count >= 10 {
                    if let type = token.first, "lbcps".contains(type) { throw unsafeEntry }
                }
            } else if line.hasPrefix("Size = ") {
                guard let size = UInt64(line.dropFirst(7)), size <= available else { throw capacityError }
                available -= size
            } else if line == "Encrypted = +" { encrypted = true }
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
