import Foundation
import Darwin

/// 一个实例负责一项同步任务。只运行固定的系统映像命令，密码仅通过标准输入传递。
/// expand 在提交任务前设置。取消状态和子进程句柄由锁保护。
final class DiskImageEngine: @unchecked Sendable {
    var expand: ((URL, String?) throws -> Void)?
    var onSpaceWarning: (@Sendable (String) -> Void)?
    typealias Space = (device: dev_t, bytes: UInt64)
    private let space: (URL) throws -> Space

    private let fm = FileManager.default
    private let lock = NSLock()
    private var cancelled = false
    private var child: Process?
    private static let prefix = ".MacRight-Image-"
    private static let invalid = ArchiveFailure.message("请选择可访问的本地 DMG 或 ISO 文件。")
    private static let unreadable = ArchiveFailure.message("无法读取磁盘映像，请检查格式和文件是否完整。")

    init(space: @escaping (URL) throws -> Space = DiskImageEngine.freeSpace) {
        self.space = space
    }

    private static func freeSpace(_ directory: URL) throws -> Space {
        let values = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let free = values[.systemFreeSize] as? NSNumber else {
            throw ArchiveFailure.message("无法读取磁盘可用空间，请检查保存位置。")
        }
        return (try info(directory.resolvingSymlinksInPath()).st_dev, free.uint64Value)
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if let child, child.isRunning { child.terminate() }
        }
    }

    private func checkpoint() throws {
        if lock.withLock({ cancelled }) { throw ArchiveFailure.cancelled }
    }

    private static func validName(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value != "." && value != ".."
            && !value.contains("/") && !value.contains(":") && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func checkPassword(_ password: String?) throws {
        if let password, password.isEmpty || password.utf8.count > 1024 || password.rangeOfCharacter(from: .controlCharacters) != nil {
            throw ArchiveFailure.message("映像密码不能为空、包含控制字符或超过 1024 字节。")
        }
    }

    private static func info(_ url: URL) throws -> stat {
        var result = stat()
        guard url.isFileURL, lstat(url.path, &result) == 0 else { throw invalid }
        return result
    }

    private static func checkImage(_ url: URL) throws {
        guard ["iso", "dmg"].contains(url.pathExtension.lowercased()),
              try info(url).st_mode & S_IFMT == S_IFREG else { throw invalid }
    }

    private struct InputSize {
        var bytes: Int64 = 0
        var estimate: UInt64 = 0

        mutating func add(_ item: stat) throws {
            let size = item.st_mode & S_IFMT == S_IFDIR ? 0 : item.st_size
            guard size >= 0, UInt64(size) + estimate < UInt64(Int64.max / 4) else {
                throw ArchiveFailure.message("所选内容过大，请分批创建映像。")
            }
            bytes += size
            estimate += UInt64(size) + 4096 // 文件系统分配单元及目录记录
        }
    }

    /// 拒绝链接和特殊文件，避免将选区外的内容带入镜像。
    private func checkTree(_ url: URL, size: inout InputSize) throws {
        func validate(_ item: URL) throws -> Bool {
            try checkpoint()
            let info = try Self.info(item)
            let type = info.st_mode & S_IFMT
            guard type == S_IFDIR || type == S_IFREG else {
                throw ArchiveFailure.message("所选内容含符号链接或特殊文件，请移除后重试。")
            }
            try size.add(info)
            return type == S_IFDIR
        }
        guard try validate(url) else { return }
        var failure: Error?
        guard let entries = fm.enumerator(at: url, includingPropertiesForKeys: [], errorHandler: { _, error in
            failure = error
            return false
        }) else { throw ArchiveFailure.message("无法枚举所选目录。") }
        for case let item as URL in entries { _ = try validate(item) }
        if let failure { throw failure }
    }

    // 生成原始映像后立即删除输入副本；扩容前删除原始映像。按实际重叠的阶段估算峰值，
    // 同盘不能把可用空间重复计算，分盘时也不能拿目标盘的余量抵扣私有目录的开销。
    private func checkSpace(_ size: InputSize, work: URL, destination: URL, kind: String, encrypted: Bool) throws {
        let scratch = try space(work)
        let output = work == destination ? scratch : try space(destination)
        let shared = scratch.device == output.device
        let mib: UInt64 = 1_048_576
        let raw = size.estimate + size.estimate / 100 + 8 * mib
        let product = raw + (kind == "UDRW" ? 65 * mib : 0)
        let workingPeak = max(2 * raw, product)
        let commonPeak = kind == "UDRW" && encrypted ? max(workingPeak, 2 * product) : workingPeak
        func require(_ bytes: UInt64, on volume: Space, _ name: String) throws {
            let expected = bytes + 16 * mib
            if volume.bytes < expected {
                let amount = ByteCountFormatter.string(fromByteCount: Int64(clamping: expected), countStyle: .file)
                throw ArchiveFailure.message("\(name)空间不足，创建映像预计需要约 \(amount) 可用空间。")
            }
        }
        if shared {
            try require(commonPeak, on: scratch, "保存位置所在磁盘")
        } else {
            try require(workingPeak, on: scratch, "本机临时目录所在磁盘")
            if kind == "UDZO" {
                try require(0, on: output, "保存位置所在磁盘")
                if output.bytes < product + 16 * mib {
                    onSpaceWarning?("目标磁盘可能无法容纳压缩映像，实际所需空间取决于压缩率。")
                }
            } else {
                try require(product, on: output, "保存位置所在磁盘")
            }
        }
    }

    // copyfile 保留原有资源分支与扩展属性，并在大文件复制期间响应取消。
    private func copyInput(_ source: URL, to target: URL) throws {
        try checkpoint()
        guard let state = copyfile_state_alloc() else { throw Self.invalid }
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { _, stage, _, _, _, context in
            guard let context, stage != COPYFILE_ERR else { return COPYFILE_QUIT }
            let engine = Unmanaged<DiskImageEngine>.fromOpaque(context).takeUnretainedValue()
            return engine.lock.withLock { engine.cancelled } ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB),
                                 unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0 else { throw Self.invalid }
        let flags = COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_EXCL | COPYFILE_CLONE
        let result = copyfile(source.path, target.path, state, copyfile_flags_t(flags))
        let code = errno
        try checkpoint()
        if result != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
    }

    func create(inputs: [URL], destination: URL, name: String, format: String, mode: String,
                password: String?, onTotalBytes: ((Int64) -> Void)? = nil,
                progress: @escaping (Double) -> Void) throws -> URL {
        try checkpoint()
        guard !inputs.isEmpty, destination.isFileURL, Self.validName(name), ["ISO", "DMG"].contains(format) else {
            throw ArchiveFailure.message("请选择输入项目、保存目录并填写有效的映像名称。")
        }
        try Self.checkPassword(password)
        let iso = format == "ISO"
        if iso && password != nil { throw ArchiveFailure.message("ISO 不支持密码保护，请改用 DMG。") }
        let kinds = ["readonly": "UDRO", "readwrite": "UDRW", "compressed": "UDZO"]
        guard iso || kinds[mode] != nil else { throw ArchiveFailure.message("不支持的映像类型。") }
        let scopes = (inputs + [destination]).filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        let parent = destination.resolvingSymlinksInPath().standardizedFileURL
        var names = Set<String>()
        var size = InputSize()
        progress(-1)
        for input in inputs {
            try checkpoint()
            let path = input.resolvingSymlinksInPath().standardizedFileURL
            guard input.isFileURL, Self.validName(input.lastPathComponent),
                  !parent.pathComponents.starts(with: path.pathComponents),
                  names.insert(input.lastPathComponent.lowercased()).inserted else {
                throw ArchiveFailure.message("请检查所选项目是否同名，保存位置不能在待打包目录内部。")
            }
            try checkTree(input, size: &size)
        }
        onTotalBytes?(size.bytes)
        try checkpoint()
        // 加密前的内容不写到目标盘。读写映像的临时扩容也需要支持 POSIX 权限的本地目录。
        let privateStage = password != nil || (!iso && mode == "readwrite")
        let directory = privateStage ? fm.temporaryDirectory : destination
        try checkSpace(size, work: directory, destination: destination,
                       kind: iso ? "ISO" : kinds[mode] ?? "", encrypted: password != nil)
        try checkpoint()
        let work = try ArchiveScratch.create(in: directory, prefix: Self.prefix)
        defer { ArchiveScratch.remove(work) }
        let outputStage = privateStage ? try ArchiveScratch.create(in: destination, prefix: Self.prefix) : work
        defer { if privateStage { ArchiveScratch.remove(outputStage) } }
        let stage = work.appendingPathComponent("contents", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        progress(0)
        for (i, input) in inputs.enumerated() {
            let target = stage.appendingPathComponent(input.lastPathComponent, isDirectory: input.hasDirectoryPath)
            try copyInput(input, to: target)
            progress(0.25 * Double(i + 1) / Double(inputs.count))
        }
        var copied = InputSize()
        try checkTree(stage, size: &copied)
        guard copied.bytes == size.bytes else { throw ArchiveFailure.message("所选内容已改变，请重新创建映像。") }
        let product = outputStage.appendingPathComponent(iso ? "image.iso" : "image.dmg")
        let volumeName = String(name.prefix(iso ? 16 : 80))
        if iso {
            try execute(["makehybrid", "-iso", "-joliet", "-default-volume-name", volumeName,
                         "-quiet", "-o", product.path, stage.path], failure: "创建 ISO 失败，请检查文件名、权限和磁盘空间。")
        } else {
            // -srcfolder 需要附加临时块设备。makehybrid 和 convert 可直接在沙盒中创建文件。
            let raw = work.appendingPathComponent("base.dmg")
            try execute(["makehybrid", "-hfs", "-hfs-volume-name", volumeName, "-quiet", "-o", raw.path, stage.path],
                        failure: "生成 HFS+ 文件系统失败，请检查所选文件名与磁盘空间。")
            try fm.removeItem(at: stage)
            progress(0.52)
            if mode == "readwrite" {
                let temporary = work.appendingPathComponent("image.dmg")
                try convert(raw, temporary, kind: "UDRW", password: nil)
                try fm.removeItem(at: raw)
                progress(0.68)
                try checkpoint()
                // 先扩容，随后才加密。辅助进程不需要创建密码。
                if let expand { try expand(temporary, nil) }
                else { try expandReadWrite(temporary, password: nil) }
                try checkpoint()
                if let password {
                    try convert(temporary, product, kind: "UDRW", password: password)
                } else {
                    if renamex_np(temporary.path, product.path, UInt32(RENAME_EXCL)) != 0 {
                        guard errno == EXDEV else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                        try copyInput(temporary, to: product)
                    }
                }
            } else if let kind = kinds[mode] {
                try convert(raw, product, kind: kind, password: password)
            }
        }
        progress(0.9)
        // imageinfo 会尝试附加临时设备，不在宿主沙盒中调用。
        guard try isEncrypted(product) == (password != nil), try Self.info(product).st_size > 0 else {
            throw ArchiveFailure.message("生成的映像与所选格式或加密设置不一致，已停止保存。")
        }
        var number = 1
        while true {
            try checkpoint()
            let suffix = number == 1 ? "" : " \(number)"
            let output = destination.appendingPathComponent(name + suffix + "." + format.lowercased(), isDirectory: false)
            if renamex_np(product.path, output.path, UInt32(RENAME_EXCL)) == 0 {
                progress(1)
                return output
            }
            let code = errno
            guard code == EEXIST || code == ENOTEMPTY else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            number += 1
        }
    }

    private func convert(_ source: URL, _ output: URL, kind: String, password: String?) throws {
        let encryption = password == nil ? [] : ["-encryption", "AES-256"]
        try execute(["convert", "-format", kind, "-quiet"] + encryption + ["-o", output.path, source.path],
                    password: password, failure: "转换磁盘映像失败，请检查可用空间和读写权限。")
    }

    /// 限定为本次创建中的未加密 HFS+ 读写映像，增加约 64 MiB 空闲空间。
    func expandReadWrite(_ url: URL, password: String?) throws {
        let parent = url.deletingLastPathComponent()
        let dir = try Self.info(parent)
        let file = try Self.info(url)
        guard password == nil, url.lastPathComponent == "image.dmg",
              parent.lastPathComponent.hasPrefix(Self.prefix),
              UUID(uuidString: String(parent.lastPathComponent.dropFirst(Self.prefix.count))) != nil,
              dir.st_mode & S_IFMT == S_IFDIR, dir.st_uid == getuid(), dir.st_mode & 0o077 == 0,
              file.st_mode & S_IFMT == S_IFREG, file.st_uid == getuid(), file.st_nlink == 1,
              file.st_size > 0, file.st_size < 16 * 1024 * 1024 * 1024 * 1024,
              try mounted()[url.resolvingSymlinksInPath().standardizedFileURL] == nil else {
            throw ArchiveFailure.message("只能扩容当前任务创建的读写映像。")
        }
        let details = try metadata(url, password: nil)
        guard details["Format"] as? String == "UDRW",
              let partitions = details["partitions"] as? [String: Any],
              let entries = partitions["partitions"] as? [[String: Any]],
              entries.contains(where: { $0["partition-hint"] as? String == "Apple_HFS" }),
              try Self.info(url).st_ino == file.st_ino else { throw Self.invalid }
        let size = file.st_size / 1_048_576 + 65
        try execute(["resize", "-size", "\(size)m", url.path], failure: "无法为读写映像预留空间，请检查磁盘空间。")
    }

    func isEncrypted(_ source: URL) throws -> Bool {
        try Self.checkImage(source)
        let result = try plist(["isencrypted", "-plist", source.path])
        guard let encrypted = result["encrypted"] as? Bool else { throw Self.unreadable }
        return encrypted
    }

    private func metadata(_ source: URL, password: String?) throws -> [String: Any] {
        let encrypted = try isEncrypted(source)
        let secret = encrypted ? password : nil
        if encrypted && secret?.isEmpty != false { throw ArchiveFailure.password }
        try Self.checkPassword(secret)
        let info: [String: Any]
        do { info = try plist(["imageinfo", "-plist", source.path], password: secret) }
        catch ArchiveFailure.message where encrypted { throw ArchiveFailure.password }
        guard let partitions = info["partitions"] as? [String: Any],
              let list = partitions["partitions"] as? [[String: Any]],
              list.contains(where: {
                  $0["partition-filesystems"] != nil || ($0["partition-hint"] as? String)?.hasPrefix("Apple_APFS") == true
              }) else {
            throw Self.unreadable
        }
        if source.pathExtension.lowercased() == "iso" {
            guard list.contains(where: {
                let systems = $0["partition-filesystems"] as? [String: Any] ?? [:]
                return systems.keys.contains { $0.hasPrefix("ISO") || $0.hasPrefix("UDF") }
            }) else { throw Self.unreadable }
        }
        return info
    }

    // ISO 9660 的主卷描述符包括小端和大端两份块数和逻辑块大小。
    private func checkISO(_ source: URL) throws {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        try handle.seek(toOffset: 16 * 2048)
        for _ in 0..<64 {
            guard let bytes = try handle.read(upToCount: 2048), bytes.count == 2048 else { break }
            let signature = String(decoding: bytes[1...5], as: UTF8.self)
            if signature == "NSR02" || signature == "NSR03" { return }
            guard signature == "CD001", bytes[0] == 1, bytes[6] == 1 else { continue }
            let count = bytes[84..<88].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let size = UInt64(bytes[130]) * 256 + UInt64(bytes[131])
            guard bytes[80..<84].elementsEqual(bytes[84..<88].reversed()),
                  bytes[128..<130].elementsEqual(bytes[130..<132].reversed()),
                  count > 0, size > 0, count * size <= length else { throw Self.unreadable }
            return
        }
        throw Self.unreadable
    }

    // hdiutil 能将任意 512 字节对齐的普通文件作为原始设备读取。
    // 对没有内嵌校验值的非加密盘还须确认存在已知的分区、文件系统或 UDIF 结构。
    private func checkRawImage(_ source: URL) throws {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        guard length >= 4096 else { throw Self.unreadable }
        try handle.seek(toOffset: 0)
        guard let header = try handle.read(upToCount: 8192), header.count >= 4096 else { throw Self.unreadable }
        func matches(_ offset: Int, _ magic: String) -> Bool {
            offset < header.count && header[offset...].starts(with: magic.utf8)
        }
        let block = Int(header[2]) * 256 + Int(header[3])
        if (matches(0, "ER") && block >= 512 && matches(block, "PM")) ||
            matches(512, "EFI PART") || matches(4096, "EFI PART") ||
            matches(32, "NXSB") || matches(1024, "H+") || matches(1024, "HX") ||
            (header[510] == 0x55 && header[511] == 0xaa) { return }
        try handle.seek(toOffset: length - 512)
        guard try handle.read(upToCount: 4) == Data("koly".utf8) else { throw Self.unreadable }
    }

    /// ISO 和可写 DMG 通常没有嵌入式校验值，此时仅检查结构和整盘可读性。
    func verify(_ source: URL, password: String?) throws {
        let encrypted = try isEncrypted(source)
        let secret = encrypted ? password : nil
        try Self.checkPassword(secret)
        if source.pathExtension.lowercased() == "iso" {
            try checkISO(source)
        } else {
            if secret == nil && encrypted { throw ArchiveFailure.password }
            do {
                try execute(["verify", "-nocache", source.path], password: secret, failure: "磁盘映像校验失败，文件可能已损坏。")
                return
            } catch ImageCheck.noChecksum {
                // 只有系统明确报告缺少校验值才做通读检查。校验不匹配不能降级为通过。
                if !encrypted { try checkRawImage(source) }
            }
        }
        let result = try plist(["checksum", "-type", "SHA256", "-plist", source.path], password: secret)
        guard let value = result["Checksum Value"] as? String, !value.isEmpty else { throw Self.unreadable }
    }

    private enum ImageCheck: Error { case noChecksum }

    private struct Mount {
        let source: URL
        let volumes: [URL]
    }

    private func records() throws -> [Mount] {
        let result = try plist(["info", "-plist"])
        guard let images = result["images"] as? [[String: Any]] else { throw Self.unreadable }
        return images.compactMap { image in
            guard let path = image["image-path"] as? String, path.hasPrefix("/"),
                  ["dmg", "iso"].contains((path as NSString).pathExtension.lowercased()),
                  (image["owner-uid"] as? NSNumber)?.uint32Value == getuid(),
                  let entities = image["system-entities"] as? [[String: Any]] else { return nil }
            let volumes = Self.mountPoints(entities)
            guard !volumes.isEmpty else { return nil }
            return Mount(source: URL(fileURLWithPath: path, isDirectory: false).resolvingSymlinksInPath().standardizedFileURL,
                         volumes: volumes)
        }
    }

    private static func mountPoints(_ entities: [[String: Any]]) -> [URL] {
        entities.compactMap { entry in
            guard let path = entry["mount-point"] as? String, path.hasPrefix("/Volumes/"),
                  let device = entry["dev-entry"] as? String, device.hasPrefix("/dev/disk") else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard url.pathComponents.count == 3, url.pathComponents[1] == "Volumes" else { return nil }
            return url
        }
    }

    func mounted() throws -> [URL: [URL]] {
        var images = [URL: [URL]]()
        for record in try records() { images[record.source, default: []] += record.volumes }
        return images
    }

    func mount(_ source: URL, password: String?) throws -> [URL] {
        try Self.checkImage(source)
        let path = source.resolvingSymlinksInPath().standardizedFileURL
        if let existing = try mounted()[path] { return existing }
        let details = try metadata(source, password: password)
        guard let properties = details["Properties"] as? [String: Any],
              properties["Software License Agreement"] as? Bool != true else {
            throw ArchiveFailure.message("该映像需要确认许可协议，请在访达中打开。")
        }
        let writable = source.pathExtension.lowercased() == "dmg" && details["Format"] as? String == "UDRW"
        let flags = writable ? [] : ["-readonly"]
        let secret = properties["Encrypted"] as? Bool == true ? password : nil
        let result = try plist(["attach", "-noautoopen", "-owners", "off", "-mount", "required", "-plist"]
                               + flags + [source.path], password: secret, attachment: true)
        guard let entries = result["system-entities"] as? [[String: Any]] else { throw Self.unreadable }
        let points = Self.mountPoints(entries)
        guard !points.isEmpty else { throw ArchiveFailure.message("磁盘映像未包含可挂载的宗卷。") }
        return points
    }

    func eject(_ source: URL) throws {
        guard source.isFileURL else { throw Self.invalid }
        let path = source.resolvingSymlinksInPath().standardizedFileURL
        let candidates = try records().filter { $0.source == path }
        guard !candidates.isEmpty else { throw ArchiveFailure.message("此映像尚未挂载。") }
        guard candidates.count == 1, let point = candidates.first?.volumes.first,
              let device = try? Self.info(point), device.st_mode & S_IFMT == S_IFDIR else {
            throw ArchiveFailure.message("未找到唯一匹配的已挂载映像，请检查访达中的宗卷。")
        }
        try execute(["detach", point.path], failure: "无法推出磁盘映像，请关闭正在使用它的文件后重试。", attachment: true)
    }

    private func plist(_ args: [String], password: String? = nil, attachment: Bool = false) throws -> [String: Any] {
        let output = try execute(args, password: password, failure: "无法读取磁盘映像或挂载信息。", attachment: attachment)
        guard let dict = try PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any] else {
            throw Self.unreadable
        }
        return dict
    }

    /// 禁止拼装 shell，所有路径均为 file URL 的绝对路径。设备操作不在中途强制终止。
    @discardableResult
    private func execute(_ args: [String], password: String? = nil,
                         failure: String, attachment: Bool = false) throws -> Data {
        try checkpoint()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil", isDirectory: false)
        p.arguments = [args[0]] + (password == nil ? [] : ["-stdinpass"]) + args.dropFirst()
        p.environment = ["LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        p.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        let output = Pipe()
        p.standardOutput = output
        p.standardError = args[0] == "verify" ? output : FileHandle.nullDevice
        if let password {
            let input = Pipe()
            try input.fileHandleForWriting.write(contentsOf: Data((password + "\0").utf8))
            try input.fileHandleForWriting.close()
            p.standardInput = input.fileHandleForReading
        } else { p.standardInput = FileHandle.nullDevice }
        try lock.withLock {
            if cancelled { throw ArchiveFailure.cancelled }
            try p.run()
            if !attachment { child = p }
        }
        defer { lock.withLock { child = nil } }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if !attachment { try checkpoint() }
        if p.terminationStatus != 0 {
            if args[0] == "verify" {
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if text.hasSuffix("has no checksum.") { throw ImageCheck.noChecksum }
                if password != nil, text.contains("认证错误") || text.lowercased().contains("authentication") {
                    throw ArchiveFailure.password
                }
            }
            throw ArchiveFailure.message(failure)
        }
        return data
    }
}
