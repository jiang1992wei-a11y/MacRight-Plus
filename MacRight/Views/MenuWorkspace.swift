import SwiftUI
import UniformTypeIdentifiers
import ImageIO

struct EntryIcon: View {
    let item: MenuEntry
    let terminal: TerminalApp
    var size: CGFloat = 17

    var body: some View {
        if let icon = item.image(terminal, size: size) {
            Image(nsImage: icon).resizable().scaledToFit()
                .frame(width: size, height: size).accessibilityHidden(true)
        }
    }
}

struct MenuWorkspace: View {
    @EnvironmentObject private var store: MenuStore
    @Binding var editing: MenuEntry?
    @Binding var preview: Bool
    @State private var query = ""
    @State private var collapsed = Set<String>()
    @State private var batch = false
    @State private var selected = Set<String>()
    @State private var renaming: String?
    @State private var name = ""
    @FocusState private var focused: Bool
    @State private var deleting: MenuEntry?
    @State private var nonce = UUID().uuidString
    @State private var destination: String?
    @State private var previewScene = MenuScene.background
    @State private var example = "Demo.java"
    @State private var compactPreview = false

    private var config: Configuration { store.config }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var rows: [MenuEntry] {
        if search.isEmpty { return config.orderedMenu.filter { !collapsed.contains($0.parent) } }
        let matches = config.entries.filter { entry in
            let keywords = [entry.title, entry.filename, entry.bundleID, entry.extensions?.joined(separator: " ") ?? "",
                            entry.kind == .command ? entry.id : ""]
            return keywords.contains { $0.localizedCaseInsensitiveContains(search) }
        }
        let ids = Set(matches.map(\.id))
        let parents = Set(matches.map(\.parent))
        return config.orderedMenu.filter { ids.contains($0.id) || parents.contains($0.id) || ids.contains($0.parent) }
    }

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 738
            HStack(alignment: .top, spacing: 16) {
                if !compact || !preview {
                    controls.frame(maxWidth: .infinity)
                }
                if preview {
                    MenuPreview(config: config, scene: $previewScene, sample: $example)
                        .frame(width: compact ? proxy.size.width : min(312, proxy.size.width * 0.33))
                }
            }
            .onAppear {
                if compact && !compactPreview { preview = false }
            }
            .onChange(of: compact) { small in
                preview = !small
                compactPreview = false
            }
            .onChange(of: preview) { compactPreview = compact && $0 }
        }
        .alert("移除“\(deleting?.title ?? "")”？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { item in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { store.change { $0.remove(item) } }
        } message: { item in
            Text(item.kind == .group ? "组内项目将移到一级菜单。" : "只移除自定义入口和模板副本，不影响应用及已创建的文件。")
        }
    }

    private var controls: some View {
        VStack(spacing: 11) {
            HStack(spacing: 9) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索菜单、后缀或应用", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("清空搜索")
                    }
                }
                .padding(.horizontal, 9).frame(height: 30)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                Button {
                    let all = Set(config.groups.map(\.id))
                    collapsed = all.isSubset(of: collapsed) ? [] : all
                } label: {
                    Image(systemName: collapsed.isEmpty ? "chevron.up.chevron.down" : "chevron.down.chevron.up")
                }.help("折叠或展开全部分组").disabled(!search.isEmpty)
                Button(batch ? "完成" : "批量管理") {
                    selected.removeAll()
                    renaming = nil
                    batch.toggle()
                }
            }
            if batch { batchBar }
            ScrollView {
                LazyVStack(spacing: 0) {
                    if rows.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").font(.title)
                            Text("没有匹配的菜单项")
                            Button("清空搜索") { query = "" }
                        }.foregroundStyle(.secondary).padding(.vertical, 56)
                    }
                    ForEach(rows) { item in
                        row(item)
                        Divider().padding(.leading, item.parent.isEmpty ? 12 : 44)
                    }
                    if !batch && search.isEmpty {
                        Label("拖到这里移至一级菜单", systemImage: "arrow.up.to.line")
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).frame(height: 38)
                            .background(destination == "root" ? Color.accentColor.opacity(0.14) : Color.clear)
                            .contentShape(Rectangle())
                            .dropDestination(for: String.self) { values, _ in
                                drop(values, onto: nil, below: false)
                            } isTargeted: { destination = $0 ? "root" : nil }
                    }
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
            HStack(spacing: 4) {
                Text("\(rows.filter { $0.kind != .group }.count) 个项目")
                Spacer()
                Text(batch ? "批量修改可一次撤销" : "双击名称改名 · 拖到组名移入分组")
            }.font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: query) { _ in selected.removeAll(); renaming = nil }
    }

    private var batchBar: some View {
        let visible = Set(rows.filter { $0.kind != .group }.map(\.id))
        return HStack(spacing: 8) {
            Button(selected == visible ? "取消全选" : "全选") {
                selected = selected == visible ? [] : visible
            }.disabled(visible.isEmpty)
            Text("已选 \(selected.count)").font(.callout).foregroundStyle(.secondary)
            Spacer()
            Group {
                Button("启用") { setEnabled(true) }
                Button("停用") { setEnabled(false) }
                Menu("移到") {
                    Button("一级菜单") { moveSelected("") }
                    ForEach(config.groups) { group in
                        Button(group.title) { moveSelected(group.id) }
                    }
                }.fixedSize()
            }.disabled(selected.isEmpty)
        }.controlSize(.small)
    }

    private func setEnabled(_ value: Bool) {
        let ids = selected
        store.change { config in
            for index in config.entries.indices where ids.contains(config.entries[index].id) {
                config.entries[index].enabled = value
            }
        }
    }

    private func moveSelected(_ parent: String) {
        let ids = selected
        store.change { $0.moveMenu(ids, into: parent) }
        collapsed.remove(parent)
        selected.removeAll()
    }

    private func drop(_ values: [String], onto target: MenuEntry?, below: Bool) -> Bool {
        guard search.isEmpty, !batch, let token = values.first, token.hasPrefix(nonce),
              let source = config.entry(String(token.dropFirst(nonce.count))), target?.id != source.id else { return false }
        let ids: Set<String> = [source.id]
        if let target, target.kind == .group && source.kind != .group {
            store.change { $0.moveMenu(ids, into: target.id) }
            collapsed.remove(target.id)
        } else if let target {
            let parent = source.kind == .group ? "" : target.parent
            let anchor = source.kind == .group && !target.parent.isEmpty ? target.parent : target.id
            let siblings = config.children(parent)
            guard let index = siblings.firstIndex(where: { $0.id == anchor }) else { return false }
            let next = below ? siblings.dropFirst(index + 1).first?.id : anchor
            store.change { $0.moveMenu(ids, into: parent, before: next) }
        } else {
            store.change { $0.moveMenu(ids, into: "") }
        }
        return true
    }

    private func row(_ item: MenuEntry) -> some View {
        let group = item.kind == .group
        let installed = item.available(config.terminal)
        let active = item.enabled && config.entry(item.parent)?.enabled != false && installed
        return HStack(spacing: 8) {
            if batch && !group {
                Toggle(item.title, isOn: Binding(get: { selected.contains(item.id) }, set: { value in
                    if value { selected.insert(item.id) } else { selected.remove(item.id) }
                })).toggleStyle(.checkbox).labelsHidden()
            } else if search.isEmpty && !batch {
                Image(systemName: "line.3.horizontal").foregroundStyle(.secondary).font(.caption)
                    .frame(width: 16, height: 35).contentShape(Rectangle())
                    .draggable(nonce + item.id) { Label(item.title, systemImage: item.symbol).padding(9) }
                    .help("拖动排序或更换分组")
            }
            if group {
                Button {
                    if collapsed.contains(item.id) { collapsed.remove(item.id) } else { collapsed.insert(item.id) }
                } label: {
                    Image(systemName: collapsed.contains(item.id) && search.isEmpty ? "chevron.right" : "chevron.down")
                        .font(.caption.bold()).frame(width: 15, height: 24)
                }.disabled(!search.isEmpty).help("折叠或展开" + item.title)
            } else if !item.parent.isEmpty { Color.clear.frame(width: 15, height: 1) }
            EntryIcon(item: item, terminal: config.terminal).foregroundStyle(group ? Color.accentColor : .secondary)
            if renaming == item.id {
                TextField("菜单名称", text: $name)
                    .focused($focused).onAppear { focused = true }
                    .onSubmit { rename(item) }
                    .onExitCommand { renaming = nil }
                Button { rename(item) } label: { Image(systemName: "checkmark") }
                Button { renaming = nil } label: { Image(systemName: "xmark") }
            } else {
                Text(item.title).fontWeight(group ? .semibold : .regular).lineLimit(1)
                    .foregroundStyle(active ? Color.primary : .secondary)
                    .help(item.title).onTapGesture(count: 2) {
                        if !batch { name = item.title; renaming = item.id }
                    }
                if !installed {
                    Text("未安装").font(.caption).foregroundStyle(.secondary)
                } else if item.visibleIn != nil || !(item.extensions ?? []).isEmpty {
                    Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(Color.accentColor)
                        .help(item.extensions?.joined(separator: ", ") ?? "已设置显示条件")
                }
                Spacer(minLength: 1)
                if !batch {
                    if group {
                        Picker("分组展示", selection: binding(item, \.submenu)) {
                            Text("平铺").tag(false)
                            Text("子菜单").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 108)
                    }
                    actions(item)
                    Toggle(item.title, isOn: binding(item, \.enabled))
                        .labelsHidden().toggleStyle(.switch).controlSize(.small).help("在访达中显示")
                }
            }
        }
        .padding(.horizontal, 10).frame(height: 42)
        .buttonStyle(.borderless)
        .background(Color.accentColor.opacity(destination == item.id ? 0.2 : group ? 0.08 : 0))
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { values, point in
            drop(values, onto: item, below: point.y > 21)
        } isTargeted: { destination = $0 ? item.id : nil }
    }

    private func binding(_ item: MenuEntry, _ key: WritableKeyPath<MenuEntry, Bool>) -> Binding<Bool> {
        Binding(get: { item[keyPath: key] }, set: { newValue in
            var change = item
            change[keyPath: key] = newValue
            store.change { $0.put(change) }
        })
    }

    private func rename(_ item: MenuEntry) {
        var change = item
        change.title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        renaming = nil
        if item.title != change.title { store.change { $0.put(change) } }
    }

    private func actions(_ item: MenuEntry) -> some View {
        let peers = config.children(item.parent)
        let index = peers.firstIndex(of: item) ?? 0
        return HStack(spacing: 3) {
            if search.isEmpty {
                ForEach([-1, 1], id: \.self) { by in
                    Button {
                        let end = index + by
                        guard peers.indices.contains(end) else { return }
                        var order = peers
                        order.swapAt(index, end)
                        store.change { $0.reorder(order, in: item.parent) }
                    } label: {
                        Image(systemName: by < 0 ? "chevron.up" : "chevron.down")
                            .font(.caption).frame(width: 17, height: 25)
                    }
                    .disabled(!peers.indices.contains(index + by))
                    .accessibilityLabel((by < 0 ? "上移" : "下移") + item.title)
                }
            }
            Button { editing = item } label: { Image(systemName: "pencil").frame(width: 20, height: 25) }
                .help("编辑图标、分组和显示条件").accessibilityLabel("编辑" + item.title)
            if item.kind != .command {
                Button { deleting = item } label: { Image(systemName: "trash").frame(width: 20, height: 25) }
                    .accessibilityLabel("移除" + item.title)
            } else { Color.clear.frame(width: 20, height: 1) }
        }
    }
}

private struct MenuPreview: View {
    let config: Configuration
    @Binding var scene: MenuScene
    @Binding var sample: String
    @State private var expanded: String?
    @Environment(\.colorScheme) var mode

    var body: some View {
        let filenames = sample.split(whereSeparator: { ",，".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let blocks = config.menuBlocks(MenuContext(scene: scene, filenames: scene == .file ? Array(filenames.prefix(1)) : filenames))
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("实时预览", systemImage: "eye").font(.headline)
                Spacer()
                Picker("场景", selection: $scene) {
                    ForEach(MenuScene.allCases) { Text($0.label).tag($0) }
                }.labelsHidden().fixedSize()
            }
            if scene.includesFiles {
                TextField(scene == .file ? "示例文件名" : "多个文件名用逗号分隔", text: $sample)
                    .textFieldStyle(.roundedBorder)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    if blocks.isEmpty { Text("此场景没有可用操作").foregroundStyle(.secondary).padding() }
                    ForEach(blocks) { block in
                        if block.id != blocks.first?.id { Divider().padding(.vertical, 4) }
                        if block.nested, let group = block.group {
                            Button {
                                expanded = expanded == group.id ? nil : group.id
                            } label: {
                                line(group, arrow: expanded == group.id ? "chevron.down" : "chevron.right")
                            }.buttonStyle(.plain)
                            if expanded == group.id {
                                ForEach(block.items) { item in line(item).padding(.leading, 14) }
                            }
                        } else {
                            ForEach(block.items) { item in line(item) }
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
                .shadow(color: .black.opacity(mode == .dark ? 0.23 : 0.08), radius: 6, y: 3)
                .padding(.horizontal, 6).padding(.vertical, 9)
            }
            Text("仅预览 MacRight+ 的菜单，点击分组可展开。").font(.caption).foregroundStyle(.secondary)
        }
        .padding(14).background(Color.primary.opacity(mode == .dark ? 0.06 : 0.035), in: RoundedRectangle(cornerRadius: 14))
    }

    private func line(_ item: MenuEntry, arrow: String? = nil) -> some View {
        HStack(spacing: 8) {
            if config.showIcons { EntryIcon(item: item, terminal: config.terminal, size: 16) }
            Text(item.title).lineLimit(1).help(item.title)
            Spacer(minLength: 0)
            if let arrow { Image(systemName: arrow).font(.caption.bold()).foregroundStyle(.secondary) }
        }.frame(height: 23).padding(.horizontal, 4).contentShape(Rectangle())
    }
}

struct VisibilityEditor: View {
    @Binding var item: MenuEntry
    @Binding var suffix: String
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("显示位置").font(.headline)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 14) {
                ForEach(item.supportedScenes) { scene in
                    Toggle(scene.label, isOn: Binding(get: { item.scenes.contains(scene) }, set: { enabled in
                        var current = item.scenes
                        if enabled { current.insert(scene) } else { current.remove(scene) }
                        item.visibleIn = MenuScene.allCases.filter { current.contains($0) }
                    }))
                }
            }
            Divider()
            Text("文件后缀").font(.headline)
            TextField("例如 java, xml, properties", text: $suffix)
            Text("留空匹配所有文件。后缀不区分大小写，多选时每个文件都要匹配。空白处与文件夹由上方选项控制。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("恢复默认条件") { item.visibleIn = nil; suffix = "" }
        }
    }
}

struct IconEditor: View {
    @Binding var item: MenuEntry
    let terminal: TerminalApp
    @Binding var error: String
    private let symbols = ["doc", "doc.text", "doc.on.doc", "doc.richtext", "doc.badge.plus", "note.text",
                           "folder", "folder.fill", "folder.badge.plus", "tray", "archivebox", "book",
                           "terminal", "chevron.left.forwardslash.chevron.right", "curlybraces", "number",
                           "cylinder", "tablecells", "chart.bar", "list.bullet", "checkmark.square", "paperclip",
                           "link", "globe", "photo", "play.rectangle", "music.note", "hammer", "wrench.and.screwdriver",
                           "gearshape", "bolt", "star", "heart", "sparkles", "tag", "flag"]
    var body: some View {
        VStack(spacing: 16) {
            HStack {
                EntryIcon(item: item, terminal: terminal, size: 32)
                Text(item.iconPNG != nil ? "自定义图片" : item.iconSymbol ?? "自动图标").lineLimit(1)
                Spacer()
                Button("导入图片…", action: importImage)
                Button("恢复自动") { item.iconPNG = nil; item.iconSymbol = nil; error = "" }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 9), spacing: 8) {
                ForEach(symbols, id: \.self) { symbol in
                    Button {
                        item.iconSymbol = symbol
                        item.iconPNG = nil
                        error = ""
                    } label: {
                        Image(systemName: symbol).font(.system(size: 17)).frame(width: 38, height: 35)
                            .background(Color.accentColor.opacity(item.iconSymbol == symbol ? 0.21 : 0.04),
                                        in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(.plain).help(symbol).accessibilityLabel(symbol)
                }
            }
            Text("应用默认使用本机图标。导入的图片缩放后随配置备份，无需保留原件。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func importImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 64,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let data = NSBitmapImageRep(cgImage: thumb).representation(using: .png, properties: [:]),
              data.count <= 65536 else {
            error = "无法读取这张图片，请换用 PNG 或 JPEG。"
            return
        }
        item.iconPNG = data
        item.iconSymbol = nil
        error = ""
    }
}
