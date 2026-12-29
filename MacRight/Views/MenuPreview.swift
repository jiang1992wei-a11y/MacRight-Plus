import SwiftUI

// 预设只提供示例选区。显示规则、顺序、标题与子菜单均由访达共用的 menuBlocks 决定。
private enum PreviewScene: String, CaseIterable, Identifiable {
    case file = "单个文件 · 示例.txt"
    case background = "文件夹空白处"
    case folder = "单个文件夹"
    case archive = "压缩包 · 资料.zip"
    case image = "磁盘映像 · 系统.dmg"
    case files = "多选文件"
    case archives = "多选压缩包"
    case folders = "多选文件夹"
    case mixed = "混合多选"
    case customFile = "自定义文件名…"
    case customFiles = "自定义多选文件…"

    var id: Self { self }

    static func suggested(for groupID: String) -> Self {
        switch groupID {
        case "archives", "archiveTools": return .archive
        case "diskImages": return .image
        default: return .file
        }
    }

    func context(sample: String) -> MenuContext {
        switch self {
        case .file: return MenuContext(scene: .file, filenames: ["示例.txt"])
        case .background: return MenuContext(scene: .background)
        case .folder: return MenuContext(scene: .folder)
        case .archive: return MenuContext(scene: .file, filenames: ["资料.zip"])
        case .image: return MenuContext(scene: .file, filenames: ["系统.dmg"])
        case .files: return MenuContext(scene: .files, filenames: ["示例.txt", "照片.jpg"])
        case .archives: return MenuContext(scene: .files, filenames: ["资料.zip", "备份.7z"])
        case .folders: return MenuContext(scene: .folders)
        case .customFile: return MenuContext(scene: .file, filenames: [sample])
        case .customFiles, .mixed:
            let names = sample.split { ",，".contains($0) }
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return MenuContext(scene: self == .mixed ? .mixed : .files, filenames: names)
        }
    }
}

struct MenuPreview: View {
    let config: Configuration
    let groupID: String
    @Binding var preview: Bool
    @State private var scene = PreviewScene.file
    @State private var sample = "Demo.java"
    @State private var samples = "示例.txt, 照片.jpg"
    @State private var expanded: String?

    var body: some View {
        let context = scene.context(sample: scene == .customFile ? sample : samples)
        let blocks = config.menuBlocks(context)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "eye").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                Text("访达预览").font(.headline)
                Spacer()
                Button { preview = false } label: {
                    Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("关闭预览").help("关闭预览")
            }
            Picker("预览场景", selection: $scene) {
                ForEach(PreviewScene.allCases) { option in Text(option.rawValue).tag(option) }
            }
            .labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity)
            if scene == .customFile {
                TextField("示例文件名", text: $sample).textFieldStyle(.roundedBorder)
            } else if scene == .customFiles || scene == .mixed {
                TextField("多个文件名用逗号分隔", text: $samples).textFieldStyle(.roundedBorder)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    menu(blocks)
                    if let message = hint(context, blocks) {
                        Label(message, systemImage: "info.circle")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 5).padding(.vertical, 6)
            }
            .padding(.horizontal, -5)
            .id(scene)
            HStack(spacing: 4) {
                Text("当前场景可用")
                Text("\(blocks.reduce(0) { $0 + $1.items.count })")
                    .monospacedDigit().fontWeight(.semibold).foregroundStyle(Color.accentColor)
                Text("项")
            }
            .font(.callout).foregroundStyle(.secondary).accessibilityElement(children: .combine)
        }
        .padding(12)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.quaternary))
        .onAppear { selectGroup() }
        .onChange(of: groupID) { _ in selectGroup() }
        .onChange(of: scene) { _ in expanded = groupID }
        .onChange(of: config.entry(groupID)?.submenu) { if $0 == true { expanded = groupID } }
    }

    private func selectGroup() {
        scene = .suggested(for: groupID)
        expanded = groupID
    }

    private func hint(_ context: MenuContext, _ blocks: [MenuBlock]) -> String? {
        let group = config.entry(groupID)
        if let group, !group.enabled { return "「\(group.title)」已停用。" }
        if context.scene.multiple { return "多选时，访达直接显示可用操作。" }
        if context.scene == .background, let folder = config.entry("newFolder"),
           folder.parent == groupID, folder.enabled {
            return "选中文件或文件夹后，才会出现「\(folder.title)」。"
        }
        guard let group else { return nil }
        guard let block = blocks.first(where: { $0.group?.id == groupID }) else {
            return "当前场景不显示「\(group.title)」。"
        }
        return block.nested ? "「\(group.title)」中的操作放在二级菜单。" : "「\(group.title)」中的操作直接显示在一级菜单。"
    }

    private func menu(_ blocks: [MenuBlock]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if blocks.isEmpty {
                Text("当前场景没有可用操作").foregroundStyle(.secondary).padding(.vertical, 16)
                    .frame(maxWidth: .infinity)
            }
            ForEach(blocks) { block in
                VStack(alignment: .leading, spacing: 0) {
                    if block.id != blocks.first?.id { Divider().padding(.vertical, 4) }
                    if block.nested, let group = block.group {
                        let open = expanded == group.id
                        Button { expanded = open ? nil : group.id } label: {
                            line(group, arrow: open ? "chevron.down" : "chevron.right")
                                .foregroundStyle(open ? Color.white : .primary)
                                .background(open ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(open ? "已展开" : "已收起")
                        if open {
                            VStack(spacing: 0) {
                                ForEach(block.items) { item in line(item) }
                            }
                            .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 1) }
                            .padding(.leading, 13).padding(.vertical, 3)
                        }
                    } else {
                        ForEach(block.items) { item in line(item) }
                    }
                }
            }
        }
        .padding(5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.1), radius: 5, y: 2)
    }

    private func line(_ item: MenuEntry, arrow: String? = nil) -> some View {
        HStack(spacing: 7) {
            if config.showIcons { EntryIcon(item: item, terminal: config.terminal, size: 15) }
            Text(item.title).lineLimit(1).help(item.title)
            Spacer(minLength: 0)
            if let arrow { Image(systemName: arrow).font(.caption.bold()).accessibilityHidden(true) }
        }
        .padding(.horizontal, 7).frame(minHeight: 26).contentShape(Rectangle())
    }
}
