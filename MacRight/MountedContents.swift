import Foundation
import Darwin

// 只读取已授权的映像宗卷，不在此处挂载或推出磁盘。普通文件和目录以外的条目不进入清单。
extension ArchiveEngine {
    private struct MountedItem {
        let member: ArchiveMember
        let inode: ino_t
    }

    private static let volumeMetadata: Set<String> = [
        ".Trashes", ".Spotlight-V100", ".fseventsd", ".TemporaryItems", ".DocumentRevisions-V100",
        ".VolumeIcon.icns", ".DS_Store", ".background"
    ]
    private static let changedVolume = ArchiveFailure.message("磁盘映像或所选项目已更改，请重新挂载并预览。")

    private func withMountedRoot<T>(_ root: URL, _ body: (Int32, dev_t) throws -> T) throws -> T {
        try checkpoint()
        guard root.isFileURL, !["/", "/Volumes"].contains(root.standardizedFileURL.path) else { throw Self.unsafeEntry }
        let scope = root.startAccessingSecurityScopedResource()
        defer { if scope { root.stopAccessingSecurityScopedResource() } }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ArchiveFailure.message("无法读取已挂载的映像，请确认目录授权或重新挂载。") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.changedVolume }
        return try body(fd, info.st_dev)
    }

    /// 用目录描述符锚定宗卷。跳过常见的 /Applications 快捷链接、硬链接、设备文件和嵌套挂载。
    private func mountedItems(_ root: Int32, device: dev_t) throws -> [MountedItem] {
        var pending: [(String, ino_t?)] = [("", nil)]
        var result: [MountedItem] = []
        var paths = Set<String>()
        var pathBytes = 0
        while let (prefix, inode) = pending.popLast() {
            try checkpoint()
            let fd = openat(root, prefix.isEmpty ? "." : prefix, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw Self.changedVolume }
            guard let stream = fdopendir(fd) else { close(fd); throw Self.changedVolume }
            defer { closedir(stream) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device, inode == nil || inode == info.st_ino else {
                throw Self.changedVolume
            }
            while true {
                try checkpoint()
                errno = 0
                guard let next = readdir(stream) else {
                    guard errno == 0 else { throw Self.changedVolume }
                    break
                }
                let rawName = withUnsafePointer(to: &next.pointee.d_name) {
                    String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                }
                guard let name = rawName else { throw Self.unsafeEntry }
                if name == "." || name == ".." || (prefix.isEmpty && Self.volumeMetadata.contains(name)) { continue }
                guard Self.validComponent(name) else { throw Self.unsafeEntry }
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.changedVolume }
                let directory = info.st_mode & S_IFMT == S_IFDIR
                guard info.st_dev == device,
                      directory || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1) else { continue }
                let path = prefix.isEmpty ? name : prefix + "/" + name
                pathBytes += path.utf8.count
                guard paths.count < 200_000, pathBytes <= 64 * 1024 * 1024, path.split(separator: "/").count <= 256 else {
                    throw Self.capacityError
                }
                guard paths.insert(path).inserted else { throw Self.changedVolume }
                let member = ArchiveMember(path: path, isDirectory: directory, size: directory ? 0 : info.st_size)
                result.append(MountedItem(member: member, inode: info.st_ino))
                if directory { pending.append((path, info.st_ino)) }
            }
        }
        guard !result.isEmpty else { throw ArchiveFailure.message("映像中没有可提取的普通文件或文件夹。") }
        return result
    }

    func listMounted(_ root: URL) throws -> [ArchiveMember] {
        try withMountedRoot(root) { fd, device in try mountedItems(fd, device: device).map(\.member) }
    }

    // 仅从重新枚举的清单中匹配选择。选目录时包含子树，选文件时只补齐其父目录。
    private func selectedItems(_ items: [MountedItem], paths: [String]?) throws -> [MountedItem] {
        guard let paths else { return items }
        var included = Set(paths)
        guard !included.isEmpty else { throw ArchiveFailure.message("请至少选择一个项目。") }
        guard included.isSubset(of: Set(items.map(\.member.path))) else { throw Self.changedVolume }
        var parents = Set<String>()
        for item in items {
            try checkpoint()
            var path = item.member.path
            if let slash = path.lastIndex(of: "/"), included.contains(String(path[..<slash])) {
                included.insert(path)
            }
            guard included.contains(path) else { continue }
            while let slash = path.lastIndex(of: "/") {
                path.removeSubrange(slash...)
                if !parents.insert(path).inserted { break }
            }
        }
        return items.filter { included.contains($0.member.path) || parents.contains($0.member.path) }
    }

    private func copyMounted(_ item: MountedItem, from root: Int32, device: dev_t, to output: Int32,
                             wrote: (Int64) -> Void) throws {
        let path = item.member.path
        let flags = O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
        let fd = openat(root, path, flags | (item.member.isDirectory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw Self.changedVolume }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == item.inode else { throw Self.changedVolume }

        // 每级父目录都由这次任务创建。用排他创建处理目标卷大小写和 Unicode 规范化冲突。
        let parentPath = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "."
        let parent = openat(output, parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw Self.unsafeEntry }
        defer { close(parent) }
        let name = (path as NSString).lastPathComponent
        if item.member.isDirectory {
            guard mkdirat(parent, name, 0o700) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            return
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size == item.member.size else {
            throw Self.changedVolume
        }
        let target = openat(parent, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC,
                            mode_t(0o600 | (info.st_mode & 0o111)))
        guard target >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let writer = FileHandle(fileDescriptor: target, closeOnDealloc: true)
        let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var remaining = info.st_size
        while remaining > 0 {
            try checkpoint()
            guard let chunk = try reader.read(upToCount: Int(min(remaining, 1024 * 1024))), !chunk.isEmpty else {
                throw Self.changedVolume
            }
            try writer.write(contentsOf: chunk)
            remaining -= Int64(chunk.count)
            wrote(Int64(chunk.count))
        }
        try writer.close()
    }

    func extractMounted(_ job: ArchiveJob, onTotalBytes: ((Int64) -> Void)? = nil,
                        progress: @escaping (Double) -> Void) throws -> [URL] {
        guard let root = job.mountedRoot, let source = job.inputs.first, job.inputs.count == 1,
              source.isFileURL, job.destination.isFileURL, Self.validComponent(job.name), !job.here else {
            throw Self.unsafeEntry
        }
        let scopes = [source, job.destination].filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        progress(-1)
        return try withMountedRoot(root) { fd, device in
            let dest = job.destination.resolvingSymlinksInPath().standardizedFileURL
            guard !dest.pathComponents.starts(with: root.resolvingSymlinksInPath().standardizedFileURL.pathComponents) else {
                throw ArchiveFailure.message("请选择映像外的保存位置。")
            }
            let files = try selectedItems(mountedItems(fd, device: device), paths: job.selectedPaths)
            let available = try capacity(dest)
            var total: Int64 = 0
            for item in files {
                try checkpoint()
                guard item.member.size >= 0, UInt64(item.member.size) <= available - UInt64(total) else { throw Self.capacityError }
                total += item.member.size
            }
            onTotalBytes?(total)
            try checkpoint()
            let stage = try ArchiveScratch.create(in: dest)
            var published = false
            defer {
                if published { ArchiveScratch.forget(stage) }
                else { ArchiveScratch.remove(stage) }
            }
            let output = open(stage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard output >= 0 else { throw Self.unsafeEntry }
            defer { close(output) }
            var bytes: Int64 = 0
            var last = -1.0
            progress(0)
            for item in files {
                try checkpoint()
                try copyMounted(item, from: fd, device: device, to: output) { count in
                    bytes += count
                    let fraction = Double(bytes) / Double(max(1, total)) * 0.98
                    if fraction - last >= 0.005 { progress(fraction); last = fraction }
                }
            }
            try inspect(stage, extracting: true, quarantine: quarantineData(source))
            try checkpoint()
            let result = try publish(stage, to: dest, name: job.name)
            published = true
            progress(1)
            return [result]
        }
    }
}
