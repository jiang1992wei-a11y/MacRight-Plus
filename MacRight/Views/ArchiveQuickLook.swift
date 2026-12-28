import SwiftUI
import QuickLookUI

// 在私有工作目录内只生成请求的一个文件。查看器销毁或被新请求替换时一并清理。
final class ArchivePreviewFile: @unchecked Sendable {
    let directory: URL
    let file: URL

    init(member: ArchiveMember) throws {
        let filename = (member.path as NSString).lastPathComponent
        guard !member.isDirectory, ArchiveEngine.validComponent(filename) else { throw ArchiveEngine.unsafeEntry }
        guard member.size >= 0, member.size <= ArchiveEngine.previewLimit else {
            throw ArchiveFailure.message("快速查看支持 64 MiB 以内的文件。可先提取此文件，再从访达打开。")
        }
        directory = try ArchiveScratch.create(in: FileManager.default.temporaryDirectory)
        file = directory.appendingPathComponent(filename, isDirectory: false)
    }

    deinit { ArchiveScratch.remove(directory) }
}

@MainActor
final class ArchivePreviewLoader: ObservableObject {
    enum State {
        case loading, password(String), available(ArchivePreviewFile), failed(String)
    }

    @Published private(set) var state: State = .loading
    private var cancelWork: (() -> Void)?
    private var token = UUID()
    private let executable: URL?

    init(executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "7zz")) {
        self.executable = executable
    }

    func close() {
        token = UUID()
        cancelWork?()
        cancelWork = nil
        state = .loading
    }

    func load(_ member: ArchiveMember, from catalog: ArchiveCatalog, source: URL, password: String,
              access: ArchiveDirectoryAccess?) {
        close()
        guard let executable else { state = .failed("找不到内置压缩引擎，请重新安装 MacRight+。"); return }
        guard !member.isDirectory && member.size <= ArchiveEngine.previewLimit else {
            state = .failed("仅支持快速查看 64 MiB 以内的单个文件。请先提取较大文件。")
            return
        }
        if member.encrypted && password.isEmpty { state = .password(""); return }
        let reader = ArchiveEngine(executable: executable)
        let client = DiskImageClient()
        let id = token
        cancelWork = { reader.cancel(); client.cancel() }
        let info = catalog.sourceInfo, mounted = catalog.mountedRoot
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { withExtendedLifetime(access) {} }
            let result = Result { () throws -> ArchivePreviewFile in
                let item = try ArchivePreviewFile(member: member)
                if let mounted {
                    guard try client.contains(source, mount: mounted) else {
                        throw ArchiveFailure.message("挂载状态已变化，请重新浏览映像。")
                    }
                    try reader.exportMounted(member, from: mounted, image: source, to: item.file, preview: true)
                } else if let info, info.source == source {
                    try reader.export(member, from: info, to: item.file,
                                      password: password.isEmpty ? nil : password, preview: true)
                } else {
                    throw ArchiveFailure.message("目录已变化，请重新读取后再试。")
                }
                return item
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, id == self.token else { return }
                self.cancelWork = nil
                switch result {
                case .success(let file): self.state = .available(file)
                case .failure(ArchiveFailure.password):
                    self.state = .password(password.isEmpty ? "" : "密码不正确或文件损坏，请重新输入。")
                case .failure(let error): self.state = .failed(error.localizedDescription)
                }
            }
        }
    }
}

// QLPreviewView 在本窗口内显示，不调用外部应用，也不打开压缩包中的可执行文件。
private struct SystemPreview: NSViewRepresentable {
    let item: ArchivePreviewFile

    func makeNSView(context: Context) -> NSView {
        guard let view = QLPreviewView(frame: NSRect(x: 0, y: 0, width: 660, height: 420), style: .normal) else {
            return NSTextField(labelWithString: "系统快速查看不可用，请提取文件后打开。")
        }
        view.shouldCloseWithWindow = false
        view.autostarts = false
        view.previewItem = item.file as NSURL
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ host: NSView, coordinator: ()) {
        guard let view = host as? QLPreviewView else { return }
        view.previewItem = nil
        view.close()
    }
}

struct ArchiveQuickLook: View {
    let member: ArchiveMember
    let catalog: ArchiveCatalog
    let source: URL
    let access: ArchiveDirectoryAccess?
    @Binding var password: String
    @StateObject private var loader = ArchivePreviewLoader()
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    private func load() {
        loader.load(member, from: catalog, source: source, password: password, access: access)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "eye").foregroundStyle(Color.accentColor)
                Text(member.path).font(.headline).lineLimit(1).truncationMode(.middle).help(member.path)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: member.size, countStyle: .file)).foregroundStyle(.secondary)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(14)
            Divider()
            Group {
                switch loader.state {
                case .loading: ProgressView("正在准备快速查看…")
                case .available(let item):
                    SystemPreview(item: item).accessibilityLabel("快速查看 " + member.path)
                case .password(let message):
                    VStack(spacing: 12) {
                        Label("此文件需要密码", systemImage: "lock").font(.headline)
                        SecureField("输入压缩包密码", text: $password).focused($focused)
                            .onSubmit { if !password.isEmpty { load() } }
                        if !message.isEmpty { Text(message).foregroundStyle(.red) }
                        Button("解锁并查看", action: load).disabled(password.isEmpty).buttonStyle(.borderedProminent)
                    }.frame(width: 300).onAppear { password = ""; focused = true }
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                        .padding(24)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 560, idealWidth: 720, maxWidth: 820, minHeight: 320, idealHeight: 480, maxHeight: 620)
        .onAppear(perform: load)
        .onDisappear { loader.close() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in loader.close() }
    }
}
