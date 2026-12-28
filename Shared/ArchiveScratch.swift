import Foundation
import Darwin

// 只管理本应用已登记的暂存目录。锁放在本机私有目录，外置盘无需支持文件锁或扩展属性。
// 活跃任务持有独占锁，异常退出时由系统释放。不能根据某个文件夹的名字判断它属于应用。
final class ArchiveScratch: @unchecked Sendable {
    struct Record: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let directory: URL
        let created: Date
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        fileprivate let birth: Int
        fileprivate let nanos: Int
        fileprivate let owner: uid_t
        var parent: URL { directory.deletingLastPathComponent() }
    }

    static let shared: ArchiveScratch = {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        // 命令行测试隔离于应用容器；只有宿主负责异常恢复。
        let base = Bundle.main.bundleIdentifier == "com.macright.app" ? support : fm.temporaryDirectory
        return ArchiveScratch(root: base.appendingPathComponent("com.macright.app/WorkRegistry", isDirectory: true))
    }()

    static func create(in parent: URL, prefix: String = ".MacRight-") throws -> URL {
        try shared.begin(in: parent, prefix: prefix)
    }
    static func remove(_ directory: URL) { shared.end(directory, published: false) }
    static func forget(_ directory: URL) { shared.end(directory, published: true) }

    private let root: URL
    private let fm = FileManager.default
    private let lock = NSLock()
    private var active: [String: (Record, FileHandle)] = [:]
    init(root: URL) { self.root = root }

    private func registryURL(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString + ".plist", isDirectory: false)
    }

    private func error(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    func begin(in parent: URL, prefix: String = ".MacRight-") throws -> URL {
        guard parent.isFileURL, [".MacRight-", ".MacRight-Image-"].contains(prefix) else { throw error(EINVAL) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let id = UUID()
        let directory = parent.appendingPathComponent(prefix + id.uuidString, isDirectory: true)
        let url = registryURL(id)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK, 0o600)
        guard fd >= 0 else { throw error() }
        let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var made = false
        do {
            guard mkdir(directory.path, 0o700) == 0 else { throw error() }
            made = true
            var st = stat()
            guard lstat(directory.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { throw error(EINVAL) }
            let record = Record(id: id, directory: directory, created: Date(), device: st.st_dev, inode: st.st_ino,
                                birth: st.st_birthtimespec.tv_sec, nanos: st.st_birthtimespec.tv_nsec, owner: st.st_uid)
            try lease.write(contentsOf: PropertyListEncoder().encode(record))
            lock.withLock { active[directory.path] = (record, lease) }
            return directory
        } catch {
            if made { _ = rmdir(directory.path) }
            _ = unlink(url.path)
            try? lease.close()
            throw error
        }
    }

    func end(_ directory: URL, published: Bool) {
        guard let (record, lease) = lock.withLock({ active.removeValue(forKey: directory.path) }) else { return }
        defer { try? lease.close() }
        if published { _ = unlink(registryURL(record.id).path) }
        else { try? erase(record) }
    }

    private func read(_ id: UUID) -> (Record, FileHandle)? {
        let fd = open(registryURL(id).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size <= 65536, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1,
              let data = try? lease.readToEnd(),
              let record = try? PropertyListDecoder().decode(Record.self, from: data),
              record.id == id, record.directory.isFileURL,
              [".MacRight-", ".MacRight-Image-"].contains(where: {
                  record.directory.lastPathComponent == $0 + id.uuidString
              }) else { return nil }
        return (record, lease)
    }

    private func erase(_ record: Record) throws {
        let dir = record.directory
        var st = stat()
        if lstat(dir.path, &st) != 0 {
            let code = errno
            guard code == ENOENT, let parent = try? record.parent.resourceValues(forKeys: [.isDirectoryKey]),
                  parent.isDirectory == true else { throw error(code) }
        } else {
            guard st.st_mode & S_IFMT == S_IFDIR, st.st_uid == record.owner,
                  st.st_dev == record.device, st.st_ino == record.inode,
                  st.st_birthtimespec.tv_sec == record.birth, st.st_birthtimespec.tv_nsec == record.nanos
            else { throw error(ESTALE) }
            try fm.removeItem(at: dir)
        }
        _ = unlink(registryURL(record.id).path)
    }

    // 启动只遍历小型本地登记表。只自动回收当前私有临时目录中的已中断任务。
    // 不扫描用户目录，不在启动时唤醒外置卷。其他位置由用户在偏好页主动清理。
    func interrupted(cleanPrivate: Bool = false) -> [Record] {
        let files = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        let temporary = fm.temporaryDirectory.standardizedFileURL.path
        var entries: [Record] = []
        for url in files where url.pathExtension == "plist" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let (record, lease) = read(id) else { continue }
            defer { try? lease.close() }
            if cleanPrivate, record.parent.standardizedFileURL.path == temporary, (try? erase(record)) != nil { continue }
            entries.append(record)
        }
        return entries.sorted { $0.created > $1.created }
    }

    func clean(_ candidate: Record) throws {
        guard let (record, lease) = read(candidate.id), record == candidate else { throw error(EBUSY) }
        defer { try? lease.close() }
        try erase(record)
    }
}
