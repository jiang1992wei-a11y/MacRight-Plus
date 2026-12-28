import Foundation
import Darwin

/// 每个任务一个实例，run 只在后台任务中调用一次。与 cancel 共享的 stopped、child 由 lock 保护。
/// 密码只经匿名管道交给内置引擎。
final class ArchiveEngine: @unchecked Sendable {
    static let creationPasswordLimit = 99
    static let extractionPasswordLimit = 512

    private let executable: URL
    private let fm = FileManager.default
    private let lock = NSLock()
    private var stopped = false
    private var child: Process?

    init(executable: URL) { self.executable = executable }

    func cancel() {
        lock.withLock {
            stopped = true
            if let child, child.isRunning { child.terminate() }
        }
    }

    private func checkpoint() throws {
        if lock.withLock({ stopped }) { throw ArchiveFailure.cancelled }
    }

    func run(_ job: ArchiveJob, progress: @escaping (Double) -> Void) throws -> [URL] {
        try checkpoint()
        guard !job.inputs.isEmpty, job.inputs.allSatisfy(\.isFileURL), job.destination.isFileURL,
              Self.validComponent(job.name), !job.name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ArchiveFailure.message("请选择本机文件和保存目录，并填写有效名称。")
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
            result = try extract(job, work, progress)
        } else {
            let file = try pack(job, work, progress)
            try checkpoint()
            result = [try publish(file, to: job.destination, name: job.name, suffix: "." + job.format.suffix)]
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

    /// 不跟随输入或解压结果中的链接；解压后也检查实际文件类型和硬链接数。
    private func inspect(_ url: URL, extracting: Bool, quarantine: Data? = nil) throws {
        func check(_ item: URL) throws -> Bool {
            try checkpoint()
            var info = stat()
            guard lstat(item.path, &info) == 0 else { throw ArchiveFailure.message("文件不可访问，请检查文件位置或权限。") }
            let type = info.st_mode & S_IFMT
            guard Self.validComponent(item.lastPathComponent),
                  type == S_IFDIR || (type == S_IFREG && (!extracting || info.st_nlink == 1)) else {
                throw Self.unsafeEntry
            }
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
        guard try check(url) else { return }
        var failure: Error?
        guard let entries = fm.enumerator(at: url, includingPropertiesForKeys: [], errorHandler: { _, error in
            failure = error
            return false
        }) else { throw ArchiveFailure.message("无法读取文件夹内容。") }
        for case let child as URL in entries { _ = try check(child) }
        if let failure { throw failure }
    }

    private func pack(_ job: ArchiveJob, _ work: URL, _ progress: @escaping (Double) -> Void) throws -> URL {
        let dest = job.destination.resolvingSymlinksInPath().standardizedFileURL
        var names = Set<String>()
        for url in job.inputs {
            let input = url.resolvingSymlinksInPath().standardizedFileURL
            guard !dest.pathComponents.starts(with: input.pathComponents) else {
                throw ArchiveFailure.message("保存位置不能在待压缩的文件夹内。")
            }
            guard names.insert(url.lastPathComponent.lowercased()).inserted else {
                throw ArchiveFailure.message("所选项目存在同名文件，请先分别改名。")
            }
            try inspect(url, extracting: false)
        }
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
        if job.password != nil {
            args.append("-p")
            if job.format == .zip { args.append("-mem=AES256") }
            else if job.hideNames { args.append("-mhe=on") }
        }
        args += ["--", (filter == nil ? file : tar).path] + job.inputs.map(\.path)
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
            try execute(["l", "-slt", "-ba", "-t" + type, "--", file.path], listing: true,
                        output: { try manifest.append($0) })
            try manifest.finish()
            guard manifest.encrypted else {
                throw ArchiveFailure.message("没有可加密的数据。若要保护空目录名称，请使用 7Z 并开启文件名加密。")
            }
        }
        return file
    }

    /// 将清单检查与提取绑定到同一份内容。优先使用同卷写时复制，其他卷逐块复制。
    private func snapshot(_ source: URL, to copy: URL) throws {
        var s = stat()
        guard lstat(source.path, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else { throw Self.unsafeEntry }
        if clonefile(source.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 { return }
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
    }

    private func capacity(_ work: URL) throws -> UInt64 {
        let space = try fm.attributesOfFileSystem(forPath: work.path)[.systemFreeSize] as? NSNumber
        let reserve: UInt64 = 16 * 1024 * 1024
        guard let bytes = space?.uint64Value, bytes > reserve else { throw Self.capacityError }
        return min(bytes - reserve, 256 * 1024 * 1024 * 1024)
    }

    private func extract(_ job: ArchiveJob, _ work: URL, _ progress: @escaping (Double) -> Void) throws -> [URL] {
        guard job.inputs.count == 1, let source = job.inputs.first else {
            throw ArchiveFailure.message("请一次选择一个压缩包。")
        }
        let copy = work.appendingPathComponent("source")
        let output = work.appendingPathComponent("result", isDirectory: true)
        try snapshot(source, to: copy)
        let input = try FileHandle(forReadingFrom: copy)
        defer { try? input.close() }
        let header = try input.read(upToCount: 8) ?? Data()
        var archive = copy
        let kind: String
        switch source.pathExtension.lowercased() {
        case "zip": kind = "zip"
        case "7z": kind = "7z"
        case "rar": kind = header.starts(with: [82, 97, 114, 33, 26, 7, 1]) ? "rar5" : "rar"
        case "tar": kind = "tar"
        case "gz", "tgz", "bz2", "tbz2", "tbz", "xz", "txz":
            kind = "tar"
            let ext = source.pathExtension.lowercased()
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
        let attr = "com.apple.quarantine"
        let length = getxattr(source.path, attr, nil, 0, 0, XATTR_NOFOLLOW)
        var quarantine: Data?
        if length > 0 {
            var data = Data(count: length)
            guard data.withUnsafeMutableBytes({ getxattr(source.path, attr, $0.baseAddress, length, 0, XATTR_NOFOLLOW) }) == length else {
                throw ArchiveFailure.message("无法读取下载文件的系统隔离标记。")
            }
            quarantine = data
        }
        try inspect(output, extracting: true, quarantine: quarantine)
        try checkpoint()
        if !job.here { return [try publish(output, to: job.destination, name: job.name)] }
        let children = try fm.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        guard !children.isEmpty else { throw ArchiveFailure.message("压缩包为空。") }
        var moved: [(URL, URL)] = []
        do {
            for child in children {
                try checkpoint()
                let name = child.lastPathComponent
                let stem = child.hasDirectoryPath ? name : (name as NSString).deletingPathExtension
                let final = try publish(child, to: job.destination, name: stem, suffix: String(name.dropFirst(stem.count)))
                moved.append((child, final))
            }
            return moved.map { $0.1 }
        } catch {
            for (original, final) in moved.reversed() {
                _ = renamex_np(final.path, original.path, UInt32(RENAME_EXCL))
            }
            throw error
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
            if stopped { throw ArchiveFailure.cancelled }
            try proc.run()
            child = proc
        }
        defer { lock.withLock { child = nil } }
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
            if proc.isRunning { proc.terminate() }
            try? reader.close()
            proc.waitUntilExit()
            throw error
        }
        proc.waitUntilExit()
        try checkpoint()
        guard proc.terminationStatus == 0 else {
            if passwordMentioned { throw ArchiveFailure.password }
            throw ArchiveFailure.message("无法完成归档操作，请检查文件完整性、格式、读写权限和剩余空间。")
        }
    }
}
