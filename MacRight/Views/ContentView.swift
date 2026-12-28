import SwiftUI
import FinderSync
import UniformTypeIdentifiers

@MainActor
final class MenuStore: ObservableObject {
    @Published private(set) var config = Configuration()
    @Published private(set) var history: [Snapshot] = []
    @Published private(set) var busy: String?
    @Published private(set) var locked = false
    @Published var error: String?
    @Published var notice = ""
    @Published private var undoStack: [Configuration] = []
    var canUndo: Bool { !undoStack.isEmpty && busy == nil && !locked }

    func undo() {
        guard canUndo, let old = undoStack.last else { return }
        Task {
            do {
                try await save(old, record: false)
                undoStack.removeLast()
            } catch { self.error = error.localizedDescription }
        }
    }

    init() { inspect(initial: true) }

    private func refreshHistory() async {
        history = await Task.detached { (try? Preferences.shared.history()) ?? [] }.value
    }

    func inspect(initial: Bool = false) {
        guard busy == nil else { return }
        busy = "正在检查配置与模板…"
        Task {
            defer { busy = nil }
            do {
                let result = try await Task.detached { try Preferences.shared.startup() }.value
                undoStack.removeAll()
                config = result.0
                locked = false
                notice = result.1 ?? (initial ? "" : "检查完成，配置和模板均可使用。")
            } catch {
                locked = true
                notice = error.localizedDescription
            }
            await refreshHistory()
        }
    }

    func save(_ next: Configuration, payload: (UUID, TemplateSource)? = nil, record: Bool = true) async throws {
        guard !locked, busy == nil else { throw SettingsError("请先在配置管理中完成检查或恢复。") }
        busy = "正在保存…"
        defer { busy = nil }
        let previous = config
        config = try await Task.detached {
            try Preferences.shared.save(next, replacing: previous, payload: payload)
        }.value
        if record && previous != config {
            undoStack.append(previous)
            if undoStack.count > 12 { undoStack.removeFirst() }
        }
        notice = ""
        await refreshHistory()
    }

    func change(_ update: (inout Configuration) -> Void) {
        guard busy == nil else { return }
        var next = config
        update(&next)
        Task {
            do { try await save(next) }
            catch { self.error = error.localizedDescription }
        }
    }

    func transfer(_ label: String, action: @escaping @Sendable (Preferences, Configuration) throws -> Configuration?) {
        guard busy == nil else { return }
        busy = label + "中…"
        let previous = config
        Task {
            defer { busy = nil }
            do {
                if let result = try await Task.detached(operation: { try action(.shared, previous) }).value {
                    undoStack.removeAll()
                    config = result
                    locked = false
                }
                await refreshHistory()
                notice = label + "完成。"
            } catch { self.error = error.localizedDescription }
        }
    }

    func binding<T>(_ path: WritableKeyPath<Configuration, T>) -> Binding<T> {
        Binding(get: { self.config[keyPath: path] }, set: { value in
            self.change { $0[keyPath: path] = value }
        })
    }
}

enum Page: String, CaseIterable, Identifiable {
    case menu = "右键菜单", templates = "文件模板", apps = "应用管理", archives = "压缩与解压"
    case images = "磁盘映像", tasks = "任务中心", archivePreferences = "压缩偏好"
    case general = "通用设置", backups = "配置管理", about = "关于"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .menu: return "contextualmenu.and.cursorarrow"
        case .templates: return "doc.on.doc"
        case .apps: return "square.grid.2x2"
        case .archives: return "archivebox"
        case .images: return "opticaldisc"
        case .tasks: return "list.bullet.rectangle"
        case .archivePreferences: return "slider.horizontal.3"
        case .general: return "gearshape"
        case .backups: return "clock.arrow.circlepath"
        case .about: return "info.circle"
        }
    }
    var hint: String {
        switch self {
        case .menu: return "调整顺序、分组、图标和显示条件。"
        case .templates: return "输入常用内容或导入文件，右键即可创建副本。"
        case .apps: return "选择打开文件或目录的应用。未安装的应用会自动隐藏。"
        case .archives: return "可预览内容、提取指定文件或转换格式。分卷包只需选择 .001 首卷。"
        case .images: return "创建、浏览和验证 DMG 或 ISO 映像，也可挂载到访达。"
        case .tasks: return "关闭窗口后任务继续执行，任务记录仅保留在本次会话。"
        case .archivePreferences: return "更改自动保存，应用于接下来的任务和访达菜单。"
        case .general: return "更改自动保存，下次打开右键菜单时生效。"
        case .backups: return "备份菜单、应用与模板，或从历史记录恢复。"
        case .about: return ""
        }
    }
}

struct ContentView: View {
    @ObservedObject var archive: ArchiveModel
    @StateObject private var store = MenuStore()
    @StateObject private var inbox = ArchiveFileInbox()
    @StateObject private var dropReader = ArchiveDropReader()
    @State private var dropTarget = false
    @AppStorage(ArchiveOpenMode.preferenceKey) private var openMode = ArchiveOpenMode.folder
    @Environment(\.scenePhase) private var phase
    @State private var enabled = false
    @State private var page = Page.menu
    @State private var editing: MenuEntry?
    @State private var reset = false
    @State private var preview = true
    @AppStorage("appearance") private var appearance = "system"

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 18) {
                if page != .about { heading.disabled(store.locked) }
                if store.locked && page != .backups {
                    Button("配置异常，前往配置管理") { page = .backups }
                } else if !store.notice.isEmpty && page != .backups && store.notice.contains("模板") {
                    Text(store.notice).foregroundStyle(.orange).lineLimit(3)
                }
                switch page {
                case .menu:
                    MenuWorkspace(editing: $editing, preview: $preview)
                        .environmentObject(store).disabled(store.locked)
                case .backups: BackupView().environmentObject(store)
                case .archives, .images: ArchiveView(model: archive)
                case .tasks:
                    ArchiveTasksView(queue: archive.queue) {
                        archive.reset()
                        page = .archives
                    }
                case .archivePreferences:
                    ArchivePreferencesView().environmentObject(store).disabled(store.locked)
                case .general: general.disabled(store.locked)
                case .about: about
                default:
                    EntryList(page: page, editing: $editing)
                        .environmentObject(store).disabled(store.locked)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 830, minHeight: 600)
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTarget, perform: acceptDrop)
        .overlay {
            if dropTarget || dropReader.loading {
                VStack(spacing: 10) {
                    if dropReader.loading { ProgressView() }
                    else { Image(systemName: "tray.and.arrow.down.fill").font(.system(size: 36)).foregroundStyle(Color.accentColor) }
                    Text(dropReader.loading ? "正在检查所选项目…" : "松开以添加文件").font(.title3.bold())
                    if dropReader.loading { Button("取消读取", action: dropReader.cancel) }
                    else { Text("自动识别压缩、解压或浏览映像，确认后再写入。").foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .overlay {
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                }
                .padding(14).allowsHitTesting(!dropTarget)
            }
        }
        .preferredColorScheme(appearance == "system" ? nil : (appearance == "dark" ? .dark : .light))
        .disabled(store.busy != nil)
        .overlay(alignment: .bottomTrailing) {
            if let operation = store.busy {
                HStack { ProgressView().controlSize(.small); Text(operation) }
                    .padding(10).background(.regularMaterial, in: Capsule()).padding()
            }
        }
        .onChange(of: store.locked) { if $0 { page = .backups } }
        .onAppear {
            refreshStatus()
            if store.busy == nil { archive.configure(store.config.archive) }
            if archive.queue.activeCount > 0 { page = .tasks }
        }
        .onChange(of: store.config.archive) { prefs in archive.configure(prefs) }
        .onChange(of: store.config.archive.notify) { enabled in
            if enabled && page == .archivePreferences { archive.requestNotifications() }
        }
        .onChange(of: archive.submitted) { _ in page = .tasks }
        .onReceive(archive.queue.$upgrading.removeDuplicates()) { if $0 { page = .tasks } }
        .onReceive(archive.queue.taskCenterRequests.filter { $0 }) { _ in
            page = .tasks
            archive.queue.taskCenterRequests.send(false)
        }
        .onOpenURL { url in
            dropReader.cancel()
            if url.scheme == ArchiveRequest.scheme {
                // 保留访达扩展的单次交接校验，右键命令不等待双击合并窗口。
                archive.receive(url)
                page = archive.mode.image ? .images : .archives
                refreshStatus()
            } else if url.isFileURL {
                inbox.receive(url) { files in
                    do {
                        // 冷启动时设置页可能仍在异步读取配置。
                        archive.configure(try Preferences.shared.menuConfiguration().archive)
                        let prior = archive.submitted
                        archive.openFiles(files, mode: openMode)
                        if prior != archive.submitted { page = .tasks }
                        else { page = archive.mode.image ? .images : .archives }
                    } catch { archive.notice = error.localizedDescription }
                }
            }
        }
        .onChange(of: page) { if $0 != .archives && $0 != .images { archive.clearPasswords() } }
        .onDisappear { dropReader.cancel(); archive.clearPasswords() }
        .alert("压缩与解压", isPresented: Binding(get: { archive.notice != nil },
                                              set: { if !$0 { archive.notice = nil } })) {
            Button("好") {}
        } message: { Text(archive.notice ?? "") }
        .onChange(of: phase) { if $0 == .active { refreshStatus() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatus()
        }
        .task {
            // 安装器先启动宿主再异步启用扩展。冷启动只在宿主侧短暂复查，不轮询访达。
            for delay in [1, 2, 4, 6] {
                guard !enabled else { break }
                do { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
                catch { return }
                refreshStatus()
            }
        }
        .sheet(item: $editing) { item in
            EntryEditor(entry: item).environmentObject(store)
        }
        .alert("无法保存或读取设置", isPresented: Binding(get: { store.error != nil },
                                                    set: { if !$0 { store.error = nil } })) {
            Button("好") {}
        } message: { Text(store.error ?? "") }
        .alert("恢复默认菜单布局？", isPresented: $reset) {
            Button("取消", role: .cancel) {}
            Button("恢复布局", role: .destructive) { store.change { $0.restoreLayout() } }
        } message: { Text("内置菜单将恢复默认名称、顺序和显示状态。自定义模板和应用会保留，并移回默认分组。重名时自动添加编号。") }
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty, !store.locked, store.busy == nil, editing == nil else { return false }
        guard !archive.queue.upgrading else { archive.notice = ArchiveQueue.upgradeMessage; return false }
        let current = archive.revision
        let preferred: ArchiveMode? = page == .archives || page == .images ? archive.mode : nil
        dropReader.load(providers, preferred: preferred) { result in
            guard archive.revision == current else { return }
            do {
                let plan = try result.get()
                archive.configure(store.config.archive)
                archive.acceptDrop(plan)
                page = archive.mode.image ? .images : .archives
            } catch { archive.notice = error.localizedDescription }
        }
        return true
    }

    private func refreshStatus() { enabled = FIFinderSyncController.isExtensionEnabled }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
                Text("MacRight+").font(.system(size: 19, weight: .bold))
            }.padding(.bottom, 12)
            forPages
            Spacer()
            Divider().padding(.bottom, 10)
            Button {
                FIFinderSyncController.showExtensionManagementInterface()
            } label: {
                HStack {
                    Circle().fill(enabled ? Color.green : .orange).frame(width: 8, height: 8)
                    Text(enabled ? "扩展已启用" : "启用 Finder 扩展").font(.callout)
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                }.padding(.horizontal, 9)
            }.buttonStyle(.plain).help("打开系统扩展设置")
        }
        .padding(.horizontal, 14).padding(.vertical, 22)
        .frame(width: 194)
        .background(.regularMaterial)
    }

    private var forPages: some View {
        ForEach(Page.allCases) { tab in
            if tab == .general { Divider().padding(.vertical, 10) }
            Button {
                if tab == .images && !archive.mode.image { archive.setMode(.makeImage) }
                if tab == .archives && archive.mode.image { archive.setMode(.pack) }
                page = tab
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: tab.symbol).font(.system(size: 15)).frame(width: 20)
                    Text(tab.rawValue).fontWeight(page == tab ? .semibold : .regular)
                    Spacer()
                    if tab == .tasks { QueueBadge(queue: archive.queue) }
                }
                .padding(.horizontal, 11).frame(height: 36)
                .foregroundStyle(page == tab ? Color.accentColor : .primary)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(page == tab ? 0.13 : 0)))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private var heading: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text(page.rawValue).font(.system(size: 23, weight: .bold))
                Text(page.hint).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            switch page {
            case .menu:
                Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!store.canUndo).help("撤销上次修改").accessibilityLabel("撤销")
                    .keyboardShortcut("z", modifiers: .command)
                Button { preview.toggle() } label: {
                    Label(preview ? "收起预览" : "实时预览", systemImage: "sidebar.right")
                }
                Button { editing = MenuEntry(kind: .group, title: "", submenu: true) } label: {
                    Label("新建分组", systemImage: "plus")
                }.buttonStyle(.borderedProminent)
            case .templates:
                Button { editing = MenuEntry(kind: .template, title: "", parent: defaultParent("files")) } label: {
                    Label("新建模板", systemImage: "plus")
                }.buttonStyle(.borderedProminent)
            case .apps:
                Button { editing = MenuEntry(kind: .application, title: "", parent: defaultParent("tools")) } label: {
                    Label("添加应用", systemImage: "plus")
                }.buttonStyle(.borderedProminent)
            default: EmptyView()
            }
        }
    }

    private func defaultParent(_ id: String) -> String {
        store.config.entry(id) == nil ? "" : id
    }

    private var general: some View {
        Form {
            Section("外观") {
                Picker("窗口主题", selection: $appearance) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }.pickerStyle(.segmented)
            }
            Section("文件与菜单") {
                Toggle("新建后在访达中选中文件或文件夹", isOn: store.binding(\.selectNewFile))
                Toggle("显示菜单图标", isOn: store.binding(\.showIcons))
                Picker("默认终端", selection: store.binding(\.terminal)) {
                    ForEach(TerminalApp.allCases) { Text($0.displayName).tag($0) }
                }
            }
            Section("Finder 扩展") {
                LabeledContent("扩展状态", value: enabled ? "已启用" : "未启用")
                Button("管理系统扩展…") { FIFinderSyncController.showExtensionManagementInterface() }
            }
            Section("菜单布局") {
                Text("恢复菜单顺序、名称和分组，保留自定义模板和应用。").foregroundStyle(.secondary)
                Button("恢复默认布局…") { reset = true }
            }
        }.formStyle(.grouped)
    }

    private var about: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 128, height: 128)
            Text("MacRight+").font(.largeTitle.bold())
            Text("版本 " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
                .foregroundStyle(.secondary)
            Text("构建 " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))
                .font(.caption).foregroundStyle(.secondary)
            Text("为访达定制右键菜单").font(.title3)
            Text("菜单和模板仅保存在这台 Mac 上。关闭主窗口后，仍可使用扩展。")
                .foregroundStyle(.secondary)
            Button("7-Zip 与开源许可") {
                if let folder = Bundle.main.resourceURL?.appendingPathComponent("7-Zip") {
                    NSWorkspace.shared.open(folder)
                }
            }.buttonStyle(.link)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// SwiftUI 为每个文档分发一次 onOpenURL。合并同一批访达选择，在授权面板关闭后再处理下一批。
@MainActor
private final class ArchiveFileInbox: ObservableObject {
    private var pending: [URL] = []
    private var draining = false

    func receive(_ url: URL, deliver: @escaping @MainActor ([URL]) -> Void) {
        pending.append(url)
        guard !draining else { return }
        draining = true
        Task { @MainActor in
            defer { draining = false }
            while !pending.isEmpty {
                try? await Task.sleep(nanoseconds: 65_000_000)
                let files = pending
                pending.removeAll()
                deliver(files)
            }
        }
    }
}

// 只让任务计数观察队列，避免进度更新触发整个菜单编辑器重绘。
private struct QueueBadge: View {
    @ObservedObject var queue: ArchiveQueue

    var body: some View {
        if queue.activeCount > 0 {
            Text(String(queue.activeCount)).font(.caption.monospacedDigit())
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
                .accessibilityLabel("\(queue.activeCount) 项未完成")
        }
    }
}
