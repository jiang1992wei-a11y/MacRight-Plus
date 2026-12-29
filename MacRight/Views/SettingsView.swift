import SwiftUI
import UniformTypeIdentifiers

struct EntryList: View {
    @EnvironmentObject var store: MenuStore
    let page: Page
    @Binding var editing: MenuEntry?
    @State private var removing: MenuEntry?

    private var rows: [MenuEntry] {
        let config = store.config
        switch page {
        case .templates: return config.entries.filter { $0.kind == .template }
        case .apps: return config.entries.filter {
            $0.kind == .application || ["vscode", "idea", "cmux", "terminal"].contains($0.id)
        }
        default: return []
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            if rows.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "doc.badge.plus").font(.system(size: 38)).foregroundStyle(Color.accentColor)
                    Text("创建第一个文件模板").font(.headline)
                    Text("例如带标题的周报、SQL 查询或已有的 Office 文件。").foregroundStyle(.secondary)
                    Button("新建模板…") {
                        editing = MenuEntry(kind: .template, title: "",
                                            parent: store.config.entry("files") == nil ? "" : "files")
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(rows) { item in
                        row(item)
                            .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
                            .listRowBackground(item.kind == .group ? Color.accentColor.opacity(0.06) : Color.clear)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.quaternary))
        .alert("移除“\(removing?.title ?? "")”？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { item in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { store.change { $0.remove(item) } }
        } message: { item in
            Text(item.kind == .group ? "组内项目将移到一级菜单。" :
                    item.kind == .template ? "这会删除模板副本。已创建的文件和导入原件不受影响。" : "仅移除右键入口，应用仍会保留。")
        }
    }

    private func binding(_ item: MenuEntry, _ path: WritableKeyPath<MenuEntry, Bool>) -> Binding<Bool> {
        Binding(get: { item[keyPath: path] }, set: { value in
            var edited = item
            edited[keyPath: path] = value
            store.change { $0.put(edited) }
        })
    }

    private func detail(_ item: MenuEntry) -> String {
        if item.kind == .template { return item.filename }
        if !item.available(store.config.terminal) { return "未找到应用，访达中已隐藏" }
        if item.kind == .application {
            return item.bundleID + (item.useDirectory ? " · 打开目录" : " · 打开所选项目")
        }
        switch item.id {
        case "idea": return "IntelliJ IDEA"
        case "vscode": return "Visual Studio Code"
        case "cmux": return "cmux"
        default: return store.config.terminal.displayName
        }
    }

    private func row(_ item: MenuEntry) -> some View {
        let active = item.enabled && store.config.entry(item.parent)?.enabled != false
        return HStack(spacing: 10) {
            EntryIcon(item: item, terminal: store.config.terminal, size: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .foregroundStyle(active ? Color.primary : .secondary).lineLimit(1)
                Text(detail(item)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { editing = item } label: { Image(systemName: "pencil").frame(width: 20, height: 24) }
                .accessibilityLabel("编辑" + item.title).help("编辑名称与分组")
            if item.kind != .command {
                Button { removing = item } label: { Image(systemName: "trash").frame(width: 20, height: 24) }
                    .accessibilityLabel("移除" + item.title).help("移除")
            } else { Color.clear.frame(width: 20, height: 1) }
            Toggle(item.title, isOn: binding(item, \.enabled)).labelsHidden()
                .toggleStyle(.switch).controlSize(.small).help("在访达中显示")
        }
        .buttonStyle(.borderless)
        .frame(height: 56)
    }
}

struct EntryEditor: View {
    @EnvironmentObject private var store: MenuStore
    @Environment(\.dismiss) private var dismiss
    @State var entry: MenuEntry
    @State private var text = ""
    @State private var imported: URL?
    @State private var fileSize: Int64 = 0
    @State private var loading = false
    @State private var originalText: String?
    @State private var importName = ""
    @State private var error = ""
    @State private var loaded = false
    @State private var readFailed = false
    @State private var tab = 0
    @State private var suffix = ""

    private var caption: String {
        let prefix = store.config.entry(entry.id) == nil ? "新建" : "编辑"
        switch entry.kind {
        case .group: return prefix + "分组"
        case .template: return prefix + "文件模板"
        case .application: return prefix + "应用入口"
        case .command: return "编辑菜单项"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(caption).font(.title2.bold())
            Picker("编辑内容", selection: $tab) {
                Text("基本信息").tag(0)
                Text("显示条件").tag(1)
                Text("图标").tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            switch tab {
            case 1: VisibilityEditor(item: $entry, suffix: $suffix)
            case 2: IconEditor(item: $entry, terminal: store.config.terminal, error: $error)
            default: basicEditor
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Divider()
            HStack {
                Toggle("显示在菜单中", isOn: $entry.enabled)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存", action: save).keyboardShortcut(.defaultAction).disabled(readFailed)
            }
        }.padding(24).frame(width: 510)
            .disabled(loading || store.busy != nil)
            .interactiveDismissDisabled(loading || store.busy != nil)
            .overlay { if loading || store.busy != nil { ProgressView() } }
            .onAppear(perform: load)
    }

    private var basicEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            if entry.kind == .application {
                HStack {
                    Button("选择应用…", action: chooseApp)
                    Text(entry.bundleID.isEmpty ? "选择一个 .app 应用" : entry.bundleID)
                        .lineLimit(1).foregroundStyle(.secondary)
                }
                Picker("打开目标", selection: $entry.useDirectory) {
                    Text("所选文件或文件夹").tag(false)
                    Text("文件所在目录或所选文件夹").tag(true)
                }
            }
            HStack {
                Text("菜单名称").frame(width: 65, alignment: .leading)
                TextField("菜单名称", text: $entry.title).labelsHidden()
            }
            if entry.kind == .group {
                Picker("访达显示方式", selection: $entry.submenu) {
                    Text("直接显示").tag(false)
                    Text("收入子菜单").tag(true)
                }.pickerStyle(.segmented)
                Text("直接显示会把操作放在一级菜单，收入子菜单会按组名展开。多选时直接显示可用操作。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Picker("所属分组", selection: $entry.parent) {
                    Text("一级菜单").tag("")
                    ForEach(store.config.groups) { Text($0.title).tag($0.id) }
                }
            }
            if entry.id == "newFolder" {
                Text("在所选项目旁新建一个空文件夹。多选时需位于同一目录，原有项目保留在原处。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if entry.kind == .template { templateEditor }
        }
    }

    private var templateEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("新文件名").frame(width: 65, alignment: .leading)
                TextField("例如 周报.md", text: $entry.filename).labelsHidden()
            }
            HStack {
                Text("模板内容").font(.headline)
                Spacer()
                Button("导入文件…", action: chooseFile)
            }
            if imported != nil {
                Label(importName + " · " + ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file),
                      systemImage: "doc").lineLimit(1)
                Button("改用空白文本") { imported = nil; text = "" }
            } else {
                TextEditor(text: $text).font(.system(.body, design: .monospaced))
                    .padding(6).frame(height: 164)
                    .background(Color(nsColor: .textBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            }
            Text("可输入 UTF-8 文本或导入文件副本。已存在同名文件时会自动编号。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        suffix = entry.extensions?.joined(separator: ", ") ?? ""
        if let id = entry.attachment {
            do { read(try Preferences.shared.attachment(id), existing: true) }
            catch { self.error = error.localizedDescription; readFailed = true }
        }
    }

    private func read(_ url: URL, existing: Bool) {
        loading = true
        Task { @MainActor in
            defer { loading = false }
            do {
                let (size, value) = try await Task.detached { () -> (Int64, String?) in
                    let size = Int64(try Transfer.regularSize(url))
                    if size <= 256 * 1024 {
                        let bytes = try Data(contentsOf: url)
                        if !bytes.contains(0), let value = String(data: bytes, encoding: .utf8),
                           Data(value.utf8) == bytes { return (size, value) }
                    }
                    return (size, nil)
                }.value
                fileSize = size
                importName = existing ? entry.filename : url.lastPathComponent
                imported = value == nil ? url : nil
                originalText = existing ? value : nil
                text = value ?? ""
                if !existing {
                    if entry.filename.isEmpty { entry.filename = url.lastPathComponent }
                    if entry.title.isEmpty { entry.title = "新建" + url.deletingPathExtension().lastPathComponent }
                }
                readFailed = false
                error = ""
            } catch {
                self.error = error.localizedDescription
                if existing { readFailed = true }
            }
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.prompt = "导入副本"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        read(url, existing: false)
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.prompt = "选择应用"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
            error = "无法识别该应用的 Bundle ID。"
            return
        }
        entry.bundleID = bundleID
        if entry.title.isEmpty { entry.title = "使用 " + url.deletingPathExtension().lastPathComponent + " 打开" }
        error = ""
    }

    private func save() {
        entry.title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let types = MenuEntry.suffixes(suffix)
        guard !types.contains(where: { $0.contains("/") || $0.contains("*") }) else {
            error = "请输入后缀，多个后缀用逗号分隔。"
            return
        }
        entry.extensions = types.isEmpty ? nil : types
        if entry.visibleIn != nil {
            var automatic = entry
            automatic.visibleIn = nil
            if automatic.scenes == entry.scenes { entry.visibleIn = nil }
        }
        var next = store.config
        var payload: (UUID, TemplateSource)?
        if entry.kind == .template {
            let oldURL = entry.attachment.flatMap { try? Preferences.shared.attachment($0) }
            let unchanged = imported != nil ? imported == oldURL : originalText == text
            if !unchanged {
                let id = UUID()
                entry.attachment = id
                entry.checksum = nil
                payload = (id, imported.map { .file($0) } ?? .bytes(Data(text.utf8)))
            }
        }
        next.put(entry)
        Task { @MainActor in
            do {
                try await store.save(next, payload: payload)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
