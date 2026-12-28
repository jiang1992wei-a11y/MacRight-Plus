import SwiftUI

extension ArchiveOpenMode {
    static let preferenceKey = "archiveDoubleClickAction"
    var title: String {
        switch self {
        case .folder: return "直接解压到同名文件夹"
        case .here: return "直接解压到当前位置"
        case .preview: return "打开压缩包预览"
        case .ask: return "每次询问解压方式"
        }
    }
}

@MainActor
struct ArchiveOpeningView: View {
    @ObservedObject private var associations = ArchiveAssociations.shared
    @ObservedObject private var grants = ArchiveFolderGrants.shared
    @AppStorage(ArchiveOpenMode.preferenceKey) private var action = ArchiveOpenMode.folder
    @State private var confirmation: Confirmation?
    private enum Confirmation: String, Identifiable {
        case associate = "关联所有压缩格式", restore = "恢复原有默认应用", clear = "清除已记住的目录"
        case dmg = "使用 MacRight+ 打开 DMG", iso = "使用 MacRight+ 打开 ISO"
        var id: String { rawValue }
    }

    var body: some View {
        Section("双击压缩包时") {
            Picker("打开操作", selection: $action) {
                ForEach(ArchiveOpenMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if action == .folder {
                Text("使用默认保存位置，沿用智能解压和重名保护。加密包会提示输入密码。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if action == .here {
                Text("直接提取到压缩包所在目录，已有文件会保留。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("已记住的目录 · \(grants.count)")
                    Text("首次解压时可授权当前目录。清除后，再次访问时可能需要重新选择。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("清除…") { confirmation = .clear }.disabled(grants.count == 0)
            }
        }
        Section {
            HStack(spacing: 8) {
                Text("已关联 \(ArchiveDocument.archives.filter(associations.handles).count) / \(ArchiveDocument.archives.count) 种压缩类型")
                    .fontWeight(.medium)
                Spacer()
                Button { associations.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("刷新默认应用").help("重新读取系统设置")
                    .disabled(associations.busy)
                Button("恢复原有默认应用") { confirmation = .restore }
                    .disabled(associations.busy || associations.restorable.isEmpty)
                Button("全部关联") { confirmation = .associate }
                    .disabled(associations.busy || ArchiveDocument.archives.allSatisfy(associations.handles))
                    .buttonStyle(.borderedProminent)
            }
            if associations.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(associations.operation)
                    Spacer()
                    Button("停止后续操作") { associations.stop() }.disabled(associations.stopping)
                }
            } else if !associations.result.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label(associations.result, systemImage: associations.failures.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                    ForEach(associations.failures, id: \.self) { reason in
                        Text(reason).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }.font(.callout)
            }
            grid(ArchiveDocument.archives)
            Text("macOS 按文件类型设置默认应用。TAR.GZ、TAR.BZ2 和 TAR.XZ 会分别与 GZ、BZ2 和 XZ 一起更改。分卷请右击 .001 首卷。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("默认打开方式")
        }
        .onAppear { associations.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            associations.refresh()
        }
        .alert(item: $confirmation) { item in
            switch item {
            case .associate:
                return Alert(title: Text("将 MacRight+ 设为默认解压应用？"),
                             message: Text("将更改 ZIP、7Z、RAR、TAR 及其压缩格式的打开方式，包括 GZ、BZ2 和 XZ。原应用会记录在本机。DMG 和 ISO 保持不变。"),
                             primaryButton: .default(Text("确认关联")) { apply(ArchiveDocument.archives, associate: true) },
                             secondaryButton: .cancel(Text("取消")))
            case .restore:
                let items = associations.restorable
                return Alert(title: Text("恢复原有默认应用？"),
                             message: Text("只恢复仍由 MacRight+ 打开且有原应用记录的 \(items.count) 种类型。其他关联保持不变。"),
                             primaryButton: .default(Text("确认恢复")) { apply(items, associate: false) },
                             secondaryButton: .cancel(Text("取消")))
            case .dmg, .iso:
                let document = ArchiveDocument.images[item == .dmg ? 0 : 1]
                return Alert(title: Text(item.rawValue + "？"),
                             message: Text("双击映像将进入浏览页。" + (item == .dmg ? "系统可能同时更改 IMG 和 UDIF 的打开方式。" : "")),
                             primaryButton: .default(Text("确认关联")) { apply([document], associate: true) },
                             secondaryButton: .cancel(Text("取消")))
            case .clear:
                return Alert(title: Text("清除已记住的目录？"), message: Text("将移除保存的授权记录，目录和文件均会保留。"),
                             primaryButton: .default(Text("清除")) { grants.clear() }, secondaryButton: .cancel(Text("取消")))
            }
        }
        Section("磁盘映像") {
            grid(ArchiveDocument.images)
            Text("默认由系统挂载。单独开启后，双击映像会打开浏览页。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func grid(_ documents: [ArchiveDocument]) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 26), GridItem(.flexible())], spacing: 12) {
            ForEach(documents) { item in
                let isCurrent = associations.handles(item)
                let previous = associations.previous[item.id]
                Toggle(isOn: Binding(get: { isCurrent }, set: { enabled in
                    if enabled, ArchiveDocument.images.contains(item) {
                        confirmation = item == ArchiveDocument.images.first ? .dmg : .iso
                    } else {
                        apply([item], associate: enabled)
                    }
                })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).fontWeight(.medium)
                        Text(associations.current[item.id]?.name ?? "未设置默认应用")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("使用 MacRight+ 打开 " + item.title)
                .disabled(associations.busy)
                .help(isCurrent ? (previous.map { "关闭后恢复为 " + $0.name } ?? "未记录原应用，请在访达的「显示简介」中选择") : "设为默认打开应用")
            }
        }
    }

    private func apply(_ items: [ArchiveDocument], associate: Bool) {
        Task { await associations.apply(items, associate: associate) }
    }
}
