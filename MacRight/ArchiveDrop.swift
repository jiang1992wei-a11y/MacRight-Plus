import AppKit
import Combine
import UniformTypeIdentifiers

/// 拖入只准备表单，不走双击的自动解压路径。检查文件在后台进行，目录即使名为 .zip 也按目录处理。
struct ArchiveDropPlan: Sendable {
    let urls: [URL]
    let mode: ArchiveMode

    init(_ candidates: [URL], preferred: ArchiveMode? = nil) throws {
        var seen = Set<String>()
        var files = [URL]()
        var archives = 0
        var images = 0
        var parents = Set<String>()
        for url in candidates {
            try Task.checkCancellation()
            guard url.isFileURL, url.baseURL == nil, [nil, "", "localhost"].contains(url.host),
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil, url.port == nil,
                  !url.pathComponents.contains(".."), url.path.hasPrefix("/"), !url.path.hasPrefix("//"),
                  !["/", "/Volumes"].contains(url.deletingLastPathComponent().standardizedFileURL.path),
                  ArchiveEngine.validComponent(url.lastPathComponent) else {
                throw SettingsError("请从访达拖入本机文件或文件夹。")
            }
            guard seen.insert(url.standardizedFileURL.path).inserted else { continue }
            let scope = url.startAccessingSecurityScopedResource()
            defer { if scope { url.stopAccessingSecurityScopedResource() } }
            var st = stat()
            guard lstat(url.path, &st) == 0, [S_IFREG, S_IFDIR].contains(st.st_mode & S_IFMT) else {
                throw SettingsError("无法读取“\(url.lastPathComponent)”。请检查访问权限，或移除链接和特殊文件。")
            }
            if st.st_mode & S_IFMT == S_IFREG {
                if ArchiveRequest.openSuffix(url) != nil { archives += 1 }
                if ArchiveRequest.isImage(url) { images += 1 }
            }
            parents.insert(url.deletingLastPathComponent().standardizedFileURL.path)
            files.append(url)
        }
        guard !files.isEmpty else { throw SettingsError("没有可以处理的项目。") }
        if files.count == 1 && images == 1 {
            mode = .browseImage
        } else if archives == files.count {
            if files.count == 1, let preferred, [.convert, .preview].contains(preferred) {
                mode = preferred
            } else { mode = .unpack }
        } else {
            guard parents.count == 1 else { throw SettingsError("打包时请拖入同一目录中的项目，批量解压可来自不同目录。") }
            mode = preferred == .makeImage ? .makeImage : .pack
        }
        urls = files
    }
}

@MainActor
final class ArchiveDropReader: ObservableObject {
    @Published private(set) var loading = false
    private var token = UUID()
    private var progress: [Progress] = []
    private var inspection: Task<ArchiveDropPlan, Error>?

    func cancel() {
        token = UUID()
        loading = false
        inspection?.cancel()
        inspection = nil
        progress.forEach { $0.cancel() }
        progress = []
    }

    func load(_ providers: [NSItemProvider], preferred: ArchiveMode?,
              completion: @escaping @MainActor (Result<ArchiveDropPlan, Error>) -> Void) {
        cancel()
        guard !providers.isEmpty else { return }
        let expected = token
        loading = true
        let group = DispatchGroup()
        var paths = Array<URL?>(repeating: nil, count: providers.count)
        // 只请求 public.file-url 的地址数据，不通过提供者加载整个大文件。
        for (index, provider) in providers.enumerated() {
            group.enter()
            let operation = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                DispatchQueue.main.async {
                    defer { group.leave() }
                    if let data { paths[index] = URL(dataRepresentation: data, relativeTo: nil) }
                }
            }
            progress.append(operation)
        }
        group.notify(queue: .main) { [weak self] in
            guard let self, self.token == expected else { return }
            self.progress = []
            let urls = paths.compactMap { $0 }
            guard urls.count == providers.count else {
                self.loading = false
                completion(.failure(SettingsError("部分项目没有有效的本地地址。请从访达重新拖入，或使用「选择…」。")))
                return
            }
            let task = Task.detached(priority: .userInitiated) { try ArchiveDropPlan(urls, preferred: preferred) }
            self.inspection = task
            Task { @MainActor in
                let result = await task.result
                guard self.token == expected else { return }
                self.inspection = nil
                self.loading = false
                completion(result)
            }
        }
    }
}
