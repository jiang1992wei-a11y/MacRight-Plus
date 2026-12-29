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
    // 矮窗口紧凑显示分组与子项，保留可点击的整行。展开更多分组时只滚动列表。
    private struct RowLayout {
        let compact: Bool
        var heading: CGFloat { compact ? 37 : 45 }
        var row: CGFloat { compact ? 30 : 39 }
        var mode: CGFloat { compact ? 35 : 40 }
        var spacing: CGFloat { compact ? 7 : 9 }
    }
    @EnvironmentObject private var store: MenuStore
    @Binding var editing: MenuEntry?
    @Binding var preview: Bool
    @Binding var expanded: Set<String>

    @State private var latestGroup = "archives"
    @State private var query = ""
    @State private var filter = MenuFilter.all
    @State private var batch = false
    @State private var selected = Set<String>()
    @State private var deleting: MenuEntry?
    @State private var renaming: MenuEntry?
    @State private var name = ""
    @State private var pendingGroup: String?
    @State private var nonce = UUID().uuidString
    @State private var destination: String?

    private var config: Configuration { store.config }
    private var filtering: Bool {
        filter != .all || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var canDrag: Bool { !batch && !filtering }

    var body: some View {
        let overview = MenuOverview(config: config, expanded: expanded, query: query, filter: filter)
        let visible = overview.visibleIDs
        VStack(spacing: 12) {
            toolbar
            if batch { batchBar(visible) }
            GeometryReader { proxy in
                HStack(alignment: .top, spacing: 12) {
                    groups(overview, layout: RowLayout(compact: proxy.size.height < 610))
                    if preview {
                        MenuPreview(config: config, groupID: previewGroup, preview: $preview)
                            .frame(width: min(288, max(204, proxy.size.width * 0.30)))
                    }
                }
            }
            HStack(spacing: 5) {
                if filtering {
                    Text("匹配 \(visible.count) 项")
                } else {
                    Text("\(config.groups.count) 个分组 · \(overview.enabledCount) / \(overview.total) 已启用")
                }
                Spacer(minLength: 0)
                Text(batch ? "批量操作可一次撤销" : filtering ? "清除筛选后可调整顺序" : "拖动排序 · 点名称编辑")
            }
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .onChange(of: query) { _ in selected.removeAll() }
        .onChange(of: filter) { _ in selected.removeAll() }
        .onChange(of: visible) { selected.formIntersection($0) }
        .alert("移除“\(deleting?.title ?? "")”？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { item in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { store.change { $0.remove(item) } }
        } message: { item in
            Text(item.kind == .group ? "组内项目将移到一级菜单。" : "只移除自定义入口和模板副本，不影响应用及已创建的文件。")
        }
        .alert("重新命名", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { item in
            TextField("菜单名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") {
                var edited = item
                edited.title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if edited.title != item.title { store.change { $0.put(edited) } }
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var previewGroup: String {
        if expanded.contains(latestGroup), config.entry(latestGroup)?.kind == .group { return latestGroup }
        return config.groups.first(where: { expanded.contains($0.id) })?.id ?? ""
    }

    private var toolbar: some View {
        let ids = Set(config.groups.map(\.id))
        let anyOpen = !expanded.isDisjoint(with: ids)
        let action = anyOpen ? "收起全部分组" : "展开全部分组"
        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索菜单、后缀或应用", text: $query)
                    .textFieldStyle(.plain).accessibilityLabel("搜索菜单、后缀或应用")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("清空搜索").accessibilityLabel("清空搜索")
                }
            }
            .padding(.horizontal, 9).frame(height: 31)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            Picker("筛选菜单项", selection: $filter) {
                ForEach(MenuFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Button { expanded = anyOpen ? [] : ids } label: {
                Image(systemName: anyOpen ? "chevron.up.chevron.down" : "chevron.down.chevron.up")
                    .frame(width: 23, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .accessibilityLabel(action).help(filtering ? "筛选时自动展开匹配项" : action)
            .disabled(filtering || ids.isEmpty)
            Button {
                selected.removeAll()
                batch.toggle()
            } label: {
                Label(batch ? "完成" : "批量管理", systemImage: batch ? "checkmark" : "checklist")
            }.fixedSize()
        }
    }

    private func groups(_ overview: MenuOverview, layout: RowLayout) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: layout.spacing) {
                    if overview.sections.isEmpty {
                        VStack(spacing: 9) {
                            Image(systemName: "magnifyingglass").font(.title).foregroundStyle(.secondary)
                            Text("没有匹配的菜单项").foregroundStyle(.secondary)
                            Button("清除筛选") { clearFilters() }
                        }.frame(maxWidth: .infinity).padding(.vertical, 60)
                    }
                    ForEach(overview.sections) { section in
                        card(section, layout: layout)
                    }
                    if canDrag {
                        Label("拖到这里移至一级菜单", systemImage: "arrow.up.to.line")
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).frame(height: 32)
                            .background(destination == "" ? Color.accentColor.opacity(0.14) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                            .dropDestination(for: String.self) { values, _ in
                                drop(values, onto: nil, below: false)
                            } isTargeted: { target("", $0) }
                    }
                }.padding(.bottom, 3)
            }
            .onChange(of: editing?.id) { _ in
                if let editing {
                    if editing.kind == .group && config.entry(editing.id) == nil { pendingGroup = editing.id }
                } else if let id = pendingGroup {
                    pendingGroup = nil
                    if config.entry(id)?.kind == .group {
                        clearFilters()
                        openGroup(id)
                        scroll.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
    }

    private func clearFilters() {
        query = ""
        filter = .all
    }

    private func openGroup(_ id: String) {
        guard !id.isEmpty else { return }
        expanded.insert(id)
        latestGroup = id
    }

    private func card(_ section: MenuSection, layout: RowLayout) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let group = section.group {
                header(group, section, height: layout.heading)
                if section.expanded {
                    Divider()
                    if !batch {
                        HStack {
                            Text("访达显示方式").font(.callout).foregroundStyle(.secondary)
                            Spacer(minLength: 5)
                            Picker("访达显示方式", selection: binding(group, \.submenu)) {
                                Text("直接显示").tag(false)
                                Text("收入子菜单").tag(true)
                            }.labelsHidden().pickerStyle(.segmented).fixedSize()
                        }
                        .padding(.horizontal, 14).frame(minHeight: layout.mode)
                        Divider()
                    }
                    if !group.enabled {
                        Text("分组已停用，重新启用后会保留各项设置。")
                            .font(.callout).foregroundStyle(.secondary)
                            .padding(.vertical, 7).padding(.horizontal, 14)
                    }
                    if section.items.isEmpty {
                        Text("将菜单项拖到组名，或从「移到分组」添加。")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                    }
                }
            } else {
                HStack(spacing: 7) {
                    Label("一级菜单", systemImage: "list.bullet").font(.headline)
                    Text("\(section.enabledCount) / \(section.total) 已启用").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }.padding(.horizontal, 14).frame(height: 36)
                    .background(Color.primary.opacity(0.025))
                Divider()
            }
            if section.expanded {
                LazyVStack(spacing: 0) {
                    ForEach(section.items) { item in
                        row(item, groupOn: section.group?.enabled != false, height: layout.row)
                            .overlay(alignment: .bottom) {
                                if item.id != section.items.last?.id { Divider().padding(.leading, 68) }
                            }
                    }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.quaternary))
    }

    private func header(_ item: MenuEntry, _ section: MenuSection, height: CGFloat) -> some View {
        let action = (section.expanded ? "收起" : "展开") + item.title
        return HStack(spacing: 9) {
            Button {
                if section.expanded { expanded.remove(item.id) }
                else { openGroup(item.id) }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: section.expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 13)
                    if canDrag {
                        MenuGroupIcon(item: item, terminal: config.terminal)
                            .draggable(nonce + item.id) { Label(item.title, systemImage: item.symbol).padding(9) }
                            .help("拖动分组图标调整顺序")
                    } else {
                        MenuGroupIcon(item: item, terminal: config.terminal)
                    }
                    Text(item.title).font(.headline).lineLimit(1).help(item.title)
                    Text(item.enabled ? "\(section.enabledCount) / \(section.total) 已启用" : "已停用")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                    if item.visibleIn != nil || !(item.extensions ?? []).isEmpty { conditionIcon(item) }
                    Spacer(minLength: 0)
                }.frame(maxWidth: .infinity, minHeight: height, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(filtering)
            .accessibilityLabel(action)
            .accessibilityValue(item.enabled ? "\(section.enabledCount) / \(section.total) 已启用" : "已停用")
            .help(filtering ? "筛选时自动展开匹配项" : action)
            if !section.expanded {
                Text(item.submenu ? "子菜单" : "直接显示").font(.callout).foregroundStyle(.secondary).fixedSize()
            }
            if !batch {
                actions(item)
                enableSwitch(item)
            }
        }
        .padding(.horizontal, 12)
        .background(Color.primary.opacity(0.025))
        .background(destination == item.id ? Color.accentColor.opacity(0.17) : Color.clear)
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { values, point in
            drop(values, onto: item, below: point.y > height / 2)
        } isTargeted: { target(item.id, $0) }
    }

    private func row(_ item: MenuEntry, groupOn: Bool, height: CGFloat) -> some View {
        let installed = item.available(config.terminal)
        let active = item.enabled && groupOn && installed
        let suffix = item.id == "archive.zip" ? "." + config.archive.format.lowercased() : item.editorSuffix
        return HStack(spacing: 9) {
            if batch {
                Toggle(item.title, isOn: Binding(get: { selected.contains(item.id) }, set: { value in
                    if value { selected.insert(item.id) } else { selected.remove(item.id) }
                })).toggleStyle(.checkbox).labelsHidden().accessibilityLabel("选择" + item.title)
            } else if canDrag {
                Canvas { context, _ in
                    for x in [4, 9] {
                        for y in [1, 6, 11] {
                            let dot = CGRect(x: x, y: y, width: 2, height: 2)
                            context.fill(Path(ellipseIn: dot), with: .foreground)
                        }
                    }
                }
                    .foregroundStyle(.secondary).opacity(0.65)
                    .frame(width: 15, height: 14).frame(height: height)
                    .contentShape(Rectangle()).accessibilityHidden(true)
                    .draggable(nonce + item.id) { Label(item.title, systemImage: item.symbol).padding(9) }
                    .help("拖动排序或更换分组")
            } else { Color.clear.frame(width: 15, height: 1) }
            MenuItemIcon(item: item, terminal: config.terminal).opacity(active ? 1 : 0.55)
            Button {
                if batch {
                    if !selected.insert(item.id).inserted { selected.remove(item.id) }
                } else { editing = item }
            } label: {
                HStack(spacing: 6) {
                    Text(item.editorTitle).lineLimit(1).foregroundStyle(active ? Color.primary : .secondary)
                    if !installed {
                        Text("未安装").font(.caption).foregroundStyle(.secondary).fixedSize()
                    } else if item.visibleIn != nil || !(item.extensions ?? []).isEmpty { conditionIcon(item) }
                    Spacer(minLength: 0)
                    if !suffix.isEmpty {
                        Text(suffix).font(.system(.caption, design: .monospaced)).lineLimit(1)
                            .foregroundStyle(.secondary).truncationMode(.middle)
                            .frame(maxWidth: 56, alignment: .leading)
                    }
                }.frame(maxWidth: .infinity, minHeight: height, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(batch ? item.title : "编辑「\(item.title)」的名称、图标和显示条件")
            .accessibilityLabel((batch ? "勾选" : "编辑") + item.title)
            if !batch {
                actions(item)
                enableSwitch(item)
            }
        }
        .padding(.leading, 18).padding(.trailing, 12)
        .background(destination == item.id ? Color.accentColor.opacity(0.15) : Color.clear)
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { values, point in
            drop(values, onto: item, below: point.y > height / 2)
        } isTargeted: { target(item.id, $0) }
    }

    private func conditionIcon(_ item: MenuEntry) -> some View {
        Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(Color.accentColor)
            .help(item.extensions?.joined(separator: ", ") ?? "已设置显示条件")
            .accessibilityLabel("已设置显示条件")
    }

    private func enableSwitch(_ item: MenuEntry) -> some View {
        Toggle(item.title, isOn: binding(item, \.enabled))
            .labelsHidden().toggleStyle(.switch).controlSize(.small)
            .accessibilityLabel((item.kind == .group ? "整组启用 " : "") + item.title)
            .help(item.kind == .group ? "启用或停用整组，保留各项设置" : "在访达中显示")
    }

    private func binding(_ item: MenuEntry, _ key: WritableKeyPath<MenuEntry, Bool>) -> Binding<Bool> {
        Binding(get: { item[keyPath: key] }, set: { value in
            if item.kind == .group { latestGroup = item.id }
            store.change { next in
                guard let i = next.entries.firstIndex(where: { $0.id == item.id }) else { return }
                next.entries[i][keyPath: key] = value
            }
        })
    }

    private func actions(_ item: MenuEntry) -> some View {
        Menu {
            Button(item.kind == .group ? "编辑分组…" : "编辑菜单项…") { editing = item }
            Button("重新命名…") { name = item.title; renaming = item }
            Divider()
            let peers = config.children(item.parent)
            if let index = peers.firstIndex(where: { $0.id == item.id }) {
                ForEach([-1, 1], id: \.self) { step in
                    Button(step < 0 ? "上移" : "下移") {
                        let end = index + step
                        guard peers.indices.contains(end) else { return }
                        var order = peers
                        order.swapAt(index, end)
                        store.change { $0.reorder(order, in: item.parent) }
                    }.disabled(filtering || !peers.indices.contains(index + step))
                }
            }
            if item.kind != .group {
                Menu("移到分组") { destinations([item.id], current: item.parent) }
            }
            if item.kind != .command {
                Divider()
                Button(item.kind == .group ? "移除分组…" : "移除…", role: .destructive) {
                    deleting = item
                }
            }
        } label: {
            Image(systemName: "ellipsis").font(.body.bold()).foregroundStyle(.secondary)
                .frame(width: 24, height: 26).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(item.title + "的更多操作").accessibilityLabel(item.title + "的更多操作")
    }

    @ViewBuilder
    private func destinations(_ ids: Set<String>, current: String? = nil) -> some View {
        Button("一级菜单") { move(ids, into: "") }.disabled(current == "")
        ForEach(config.groups) { group in
            Button(group.title) { move(ids, into: group.id) }.disabled(current == group.id)
        }
    }

    private func move(_ ids: Set<String>, into parent: String, before anchor: String? = nil) {
        guard !ids.isEmpty else { return }
        store.change { $0.moveMenu(ids, into: parent, before: anchor) }
        openGroup(parent)
        selected.removeAll()
    }

    private func batchBar(_ visible: Set<String>) -> some View {
        let ids = selected.intersection(visible)
        return HStack(spacing: 8) {
            Button(ids == visible && !ids.isEmpty ? "取消全选" : "全选可见项") {
                selected = ids == visible ? [] : visible
            }.disabled(visible.isEmpty)
            Text("已选 \(ids.count) 项").font(.callout).foregroundStyle(.secondary)
            Spacer()
            Group {
                Button("启用") { setEnabled(ids, true) }
                Button("停用") { setEnabled(ids, false) }
                Menu("移到分组") { destinations(ids) }.fixedSize()
            }.disabled(ids.isEmpty)
        }
        .controlSize(.small)
        .padding(8).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func setEnabled(_ ids: Set<String>, _ value: Bool) {
        store.change { next in
            for i in next.entries.indices where ids.contains(next.entries[i].id) {
                next.entries[i].enabled = value
            }
        }
        selected.removeAll()
    }

    private func target(_ id: String, _ entered: Bool) {
        if entered && canDrag { destination = id }
        else if destination == id { destination = nil }
    }

    private func drop(_ values: [String], onto target: MenuEntry?, below: Bool) -> Bool {
        destination = nil
        guard canDrag, let token = values.first, token.hasPrefix(nonce),
              let source = config.entry(String(token.dropFirst(nonce.count))), target?.id != source.id else { return false }
        let ids: Set<String> = [source.id]
        if let target, target.kind == .group && source.kind != .group {
            move(ids, into: target.id)
        } else if let target {
            let parent = source.kind == .group ? "" : target.parent
            let anchor = source.kind == .group && !target.parent.isEmpty ? target.parent : target.id
            let peers = config.children(parent).filter { $0.id != source.id }
            guard let index = peers.firstIndex(where: { $0.id == anchor }) else { return false }
            let next = below ? peers.dropFirst(index + 1).first?.id : anchor
            move(ids, into: parent, before: next)
        } else {
            move(ids, into: "")
        }
        return true
    }
}

private struct MenuGroupIcon: View {
    let item: MenuEntry
    let terminal: TerminalApp

    private var style: (Color, String) {
        switch item.id {
        case "files": return (.blue, "folder")
        case "archives": return (.orange, "archivebox")
        case "archiveTools": return (.purple, "shippingbox")
        case "diskImages": return (.teal, "opticaldisc")
        case "tools": return (.indigo, "terminal")
        default: return (.accentColor, "folder")
        }
    }

    var body: some View {
        Group {
            if item.iconPNG != nil {
                EntryIcon(item: item, terminal: terminal, size: 24)
            } else {
                Image(systemName: item.iconSymbol ?? style.1)
                    .font(.body.weight(.medium)).foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(style.0.gradient, in: RoundedRectangle(cornerRadius: 6))
            }
        }.accessibilityHidden(true)
    }
}

private struct MenuItemIcon: View {
    let item: MenuEntry
    let terminal: TerminalApp

    private var color: Color {
        switch item.id {
        case "docx", "newFolder", "custom", "sql": return .blue
        case "xlsx": return .green
        case "pptx": return .orange
        case "json": return .purple
        case "yaml": return .pink
        default:
            switch item.parent {
            case "archives": return .orange
            case "archiveTools": return .purple
            case "diskImages": return .teal
            default: return .secondary
            }
        }
    }

    var body: some View {
        Group {
            if item.iconPNG != nil || item.iconSymbol != nil || !item.appIDs(terminal).isEmpty {
                EntryIcon(item: item, terminal: terminal, size: 18)
            } else if let letter = ["docx": "W", "xlsx": "X", "pptx": "P", "md": "M", "yaml": "Y"][item.id] {
                ZStack(alignment: .bottom) {
                    Image(systemName: "doc").font(.title2)
                    Text(letter).font(.caption2.bold()).padding(.bottom, 2)
                }.foregroundStyle(color)
            } else {
                Image(systemName: item.symbol).font(.title3).foregroundStyle(color)
            }
        }
        .frame(width: 22, height: 23).accessibilityHidden(true)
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
