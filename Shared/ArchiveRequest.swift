import AppKit

enum ArchiveAction: String, Codable {
    // zip 是 1.3 已保存的快速压缩命令 ID，实际格式由偏好设置决定。
    case zip, pack, encrypt, separate, extract, here, unpack

    var extracting: Bool { self == .extract || self == .here || self == .unpack }
}

// URL 中只有一次性随机 ID，不能指定任意源文件、输出路径或启动参数。
// 仅在点击命令后交接所选项目及其直接父目录的临时访问权限。
struct ArchiveRequest: Codable {
    let action: ArchiveAction
    let parent: URL
    let names: [String]
    let bookmark: Data?
    let created: Date
    static let scheme = "macright-archive"
    private static let extensions = [".tar.bz2", ".tar.gz", ".tar.xz", ".tbz2", ".tgz", ".txz", ".tar",
                                     ".zip", ".7z", ".rar", ".zip.001", ".7z.001"]

    // 首卷带有完整复合后缀；在菜单阶段不枚举同目录中的其余分卷。
    static func suffix(of filename: String) -> String? {
        let name = filename.lowercased()
        return extensions.first { name.hasSuffix($0) && name.count > $0.count }
    }

    static func suffix(_ url: URL) -> String? { suffix(of: url.lastPathComponent) }

    static func isArchive(_ url: URL) -> Bool { suffix(url) != nil }

    static func send(action: ArchiveAction, urls: [URL]) throws {
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app" else { throw SettingsError("找不到 MacRight+，请重新安装。") }
        let (link, file) = try stage(action: action, urls: urls, store: .shared)
        DispatchQueue.main.async {
            NSWorkspace.shared.open([link], withApplicationAt: app, configuration: .init()) { _, error in
                if error != nil {
                    try? FileManager.default.removeItem(at: file)
                    DispatchQueue.main.async {
                        let alert = NSAlert()
                        alert.messageText = "无法启动 MacRight+"
                        alert.informativeText = "请从“应用程序”中打开 MacRight+ 后重试。"
                        alert.runModal()
                    }
                }
            }
        }
    }

    static func stage(action: ArchiveAction, urls: [URL], store: Preferences) throws -> (URL, URL) {
        guard let parent = urls.first?.deletingLastPathComponent(), parent.isFileURL,
              !["/", "/Volumes"].contains(parent.path),
              urls.allSatisfy({ $0.isFileURL && $0.deletingLastPathComponent().path == parent.path }),
              action != .separate || urls.count > 1,
              !action.extracting || urls.allSatisfy({ !$0.hasDirectoryPath && isArchive($0) }) else {
            throw SettingsError("请选择同一目录中的项目。批量解压仅支持压缩包或分卷的 .001 首卷。")
        }
        let dir = try directory(store)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // 清理主程序尚未接收就中断的旧任务。
        if let stale = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for file in stale where UUID(uuidString: file.lastPathComponent) != nil {
                if let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   date.timeIntervalSinceNow < -300 { try? fm.removeItem(at: file) }
            }
        }
        let bookmark = try? parent.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let request = Self(action: action, parent: parent, names: urls.map(\.lastPathComponent),
                           bookmark: bookmark, created: Date())
        let id = UUID().uuidString
        let file = dir.appendingPathComponent(id, isDirectory: false)
        let data = try PropertyListEncoder().encode(request)
        guard data.count <= 8 * 1024 * 1024 else { throw SettingsError("选择的项目过多，请分次操作。") }
        try data.write(to: file, options: .withoutOverwriting)
        return (URL(string: "\(scheme)://request/\(id)")!, file)
    }

    private static func directory(_ store: Preferences) throws -> URL {
        guard let root = store.root else { throw SettingsError("无法读取共享目录。") }
        return root.appendingPathComponent("ArchiveRequests", isDirectory: true)
    }

    static func receive(_ url: URL, store: Preferences = .shared) throws -> ArchiveRequest {
        let invalid = SettingsError("压缩任务已失效，请重新右击所选项目。")
        guard let id = UUID(uuidString: url.lastPathComponent),
              url.absoluteString == "\(scheme)://request/\(id.uuidString)" else { throw invalid }
        let file = try directory(store).appendingPathComponent(id.uuidString, isDirectory: false)
        guard let size = try? Transfer.regularSize(file), size <= 8 * 1024 * 1024,
              let data = try? Data(contentsOf: file) else { throw invalid }
        try FileManager.default.removeItem(at: file)
        let r = try PropertyListDecoder().decode(Self.self, from: data)
        guard abs(r.created.timeIntervalSinceNow) < 300, r.parent.isFileURL,
              !["/", "/Volumes"].contains(r.parent.standardizedFileURL.path),
              !r.names.isEmpty, r.action != .separate || r.names.count > 1,
              !r.action.extracting || r.names.allSatisfy({ suffix(of: $0) != nil }),
              r.names.allSatisfy({ !["", ".", ".."].contains($0) && !$0.contains("/") && !$0.contains("\0") })
        else { throw invalid }
        return r
    }

    func resolveParent() -> URL {
        var stale = false
        if let bookmark,
           let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale),
           !stale, url.path == parent.path {
            return url
        }
        return parent
    }
}
