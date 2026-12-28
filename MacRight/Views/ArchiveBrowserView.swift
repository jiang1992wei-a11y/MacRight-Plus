import SwiftUI
import AppKit

struct ArchiveBrowserView: View {
    @ObservedObject var model: ArchiveModel
    @ObservedObject var browser: ArchiveBrowser
    @State private var details = false
    private var image: Bool { model.mode == .browseImage }
    private var mounted: Bool { !browser.mounts.isEmpty }

    var body: some View {
        HStack(spacing: 10) {
            Label(image ? (mounted ? "已挂载" : "磁盘映像") : "压缩包内容",
                  systemImage: image ? "externaldrive" : "archivebox")
                .font(.headline)
            if let size = browser.catalog?.sourceInfo?.packedSize ?? browser.size {
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .foregroundStyle(.secondary).font(.callout)
            }
            if let catalog = browser.catalog, let file = browser.source {
                Button { details.toggle() } label: { Image(systemName: "info.circle") }
                    .accessibilityLabel("查看详细信息").help("查看详细信息")
                    .popover(isPresented: $details) {
                        ArchiveDetails(catalog: catalog, source: file, size: browser.size, modified: browser.modified)
                    }
            }
            Spacer()
            if browser.busy {
                ProgressView().controlSize(.small)
                if browser.canCancel { Button("取消", action: browser.cancel) }
            } else if browser.source == nil {
                Button("重新读取") { model.preview() }
            } else {
                if image {
                    Button("验证") { browser.run(.verify) }
                    if mounted {
                        Button("推出") { browser.run(.eject) }
                    } else {
                        Button("挂载") { browser.run(.mount) }
                    }
                } else {
                    Button("转换格式") { model.setMode(.convert) }
                    Button("测试完整性", action: model.testArchive)
                }
                Button { browser.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .help("重新读取目录").accessibilityLabel("重新读取目录")
            }
        }
        if mounted {
            ForEach(browser.mounts, id: \.self) { volume in
                HStack {
                    Text(volume.path).lineLimit(1).truncationMode(.middle).help(volume.path)
                    Spacer()
                    Button("在访达中打开") { NSWorkspace.shared.open(volume) }
                    Button("浏览卷内文件") { browser.run(.readVolume, volume: volume) }
                }.disabled(browser.busy)
            }
        }
        if !browser.status.isEmpty {
            Text(browser.status).foregroundStyle(.secondary).font(.callout)
        }
        if !browser.error.isEmpty {
            Label(browser.error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red).font(.callout).textSelection(.enabled)
        }
        if let action = browser.locked {
            Divider()
            HStack {
                Label(image ? "映像密码" : "解锁压缩包", systemImage: "lock.fill")
                SecureField("请输入密码", text: $browser.password)
                    .onSubmit { if !browser.password.isEmpty { browser.run(action) } }
                Button(action == .mount ? "解锁并挂载" : action == .verify ? "解锁并验证" : "解锁") {
                    browser.run(action)
                }.disabled(browser.password.isEmpty).buttonStyle(.borderedProminent)
                if browser.catalog != nil {
                    Button("取消") { browser.dismissUnlock() }
                }
            }
        }
        if let catalog = browser.catalog {
            Divider()
            // 提交任务会立即清空目录，退场中的列表仍可能读取旧值。保留当前快照，
            // 不对可选 Binding 强制解包，也不把过期的编辑写入下一次预览。
            CatalogView(catalog: Binding(get: {
                guard let current = browser.catalog, current.id == catalog.id else { return catalog }
                return current
            }, set: { value in
                if browser.catalog?.id == catalog.id { browser.catalog = value }
            }), model: model, browser: browser)
                .disabled(browser.busy).id(catalog.id)
            if catalog.mountedRoot != nil {
                Text("仅提取普通文件与文件夹，跳过链接、特殊文件和系统卷元数据。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if catalog.containsEncryptedFiles {
                HStack {
                    Label("加密文件", systemImage: "lock.fill")
                    SecureField("预览或拖出时使用的密码", text: $browser.password)
                        .accessibilityLabel("预览与拖出密码")
                    Text("仅用于当前压缩包").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct ArchiveDetails: View {
    let catalog: ArchiveCatalog
    let source: URL
    let size: Int64?
    let modified: Date?

    private func bytes(_ amount: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: amount, countStyle: .file)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(source.lastPathComponent, systemImage: ArchiveRequest.isImage(source) ? "opticaldisc" : "archivebox")
                .font(.headline).lineLimit(2)
            Divider()
            LabeledContent("格式", value: (ArchiveRequest.openSuffix(source)?.dropFirst().uppercased()
                ?? source.pathExtension.uppercased()).replacingOccurrences(of: ".001", with: ""))
            LabeledContent("目录内容", value: "\(catalog.fileCount) 个文件 · \(catalog.items.count - catalog.fileCount) 个文件夹")
            if let packed = catalog.sourceInfo?.packedSize ?? size {
                LabeledContent("源文件大小", value: bytes(packed))
                if !ArchiveRequest.isImage(source) && catalog.unpackedBytes > 0 {
                    let ratio = Double(packed) / Double(catalog.unpackedBytes)
                    LabeledContent("压缩后 / 原大小", value: ratio.formatted(.percent.precision(.fractionLength(1))))
                }
            }
            LabeledContent("展开大小", value: bytes(catalog.unpackedBytes))
            LabeledContent("已选大小", value: bytes(catalog.selectedBytes))
            if let info = catalog.sourceInfo {
                if info.volumeCount > 1 { LabeledContent("分卷", value: "\(info.volumeCount) 卷 · 已合计") }
                if !info.methods.isEmpty {
                    LabeledContent("压缩方法", value: info.methods.joined(separator: "、")).lineLimit(3)
                }
                if !ArchiveRequest.isImage(source) {
                    LabeledContent("密码保护", value: info.encrypted ? "包含加密内容" : "未检测到加密标记")
                }
            }
            if let modified { LabeledContent("修改时间", value: modified.formatted()) }
            Divider()
            Text(source.path).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
        }.padding(16).frame(width: 348)
    }
}

private struct CatalogView: View {
    @Binding var catalog: ArchiveCatalog
    @ObservedObject var model: ArchiveModel
    @ObservedObject var browser: ArchiveBrowser
    @State private var result: (term: String, rows: [Int])?
    @State private var focused: Int?
    @State private var preview: ArchiveMember?
    @FocusState private var editingQuery: Bool

    private func select(_ index: Int) {
        editingQuery = false
        focused = index
    }

    private func look(_ index: Int) {
        guard catalog.items.indices.contains(index), !catalog.items[index].isDirectory else { return }
        select(index)
        preview = catalog.items[index]
    }

    private func drag(_ member: ArchiveMember?) -> some View {
        ArchiveDragSource(label: member.map { "拖出 " + $0.path } ?? "将勾选的项目拖到访达", prepare: {
            guard let source = browser.source, browser.catalog?.id == catalog.id, !browser.busy else { return nil }
            guard !model.queue.upgrading else { model.notice = ArchiveQueue.upgradeMessage; return nil }
            let members = member.map { [$0] } ?? ArchiveDragRequest.selected(in: catalog)
            return ArchiveDragRequest(source: source, members: members,
                                      password: browser.password.isEmpty ? nil : browser.password,
                                      mountedRoot: catalog.mountedRoot, access: model.accessForExport(source),
                                      sourceInfo: catalog.sourceInfo)
        }, onError: { message in model.notice = message })
    }

    var body: some View {
        let term = catalog.searchTerm
        let searching = !term.isEmpty
        let waiting = searching && result?.term != term
        let visible = searching ? (result?.rows ?? []) : catalog.folderContents
        HStack(spacing: 8) {
            Text("\(catalog.fileCount) 个文件 · \(catalog.items.count - catalog.fileCount) 个文件夹")
                .foregroundStyle(.secondary).font(.callout)
            Spacer()
            Button { if let focused { look(focused) } } label: {
                Label("快速查看", systemImage: "eye")
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(focused == nil || waiting || editingQuery)
            .help("点选文件名后按空格快速查看")
            Label("拖出所选", systemImage: "hand.draw")
                .padding(.horizontal, 9).frame(height: 24)
                .foregroundStyle(catalog.hasSelection ? Color.accentColor : Color.secondary)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                .overlay { drag(nil).disabled(!catalog.hasSelection) }
        }
        .onChange(of: catalog.folder) { _ in focused = nil }
        .onChange(of: term) { _ in focused = nil }
        .sheet(item: $preview) { member in
            if let source = browser.source {
                ArchiveQuickLook(member: member, catalog: catalog, source: source,
                                 access: model.accessForExport(source), password: $browser.password)
            }
        }
        HStack(spacing: 8) {
            Button {
                if searching { catalog.query = "" }
                else { catalog.folder = (catalog.folder as NSString).deletingLastPathComponent }
            } label: { Image(systemName: "chevron.left") }
                .disabled(!searching && catalog.currentIsRoot)
                .accessibilityLabel(searching ? "结束搜索" : "上一级")
            Text(searching ? "搜索结果" : catalog.currentIsRoot ? "全部内容" : catalog.folder)
                .fontWeight(.medium).lineLimit(1).truncationMode(.head).help(catalog.folder)
            Spacer(minLength: 0)
            TextField("搜索全部路径", text: $catalog.query)
                .textFieldStyle(.roundedBorder).frame(maxWidth: 180).accessibilityLabel("搜索全部路径")
                .focused($editingQuery)
            if searching {
                Button("仅选结果") { catalog.selectMatches(visible, choice: .only) }
                    .disabled(waiting || visible.isEmpty).help("只选中匹配的文件和目录，移除其他勾选")
                Menu {
                    Button("将结果加入选择") { catalog.selectMatches(visible, choice: .add) }
                    Button("取消选择结果") { catalog.selectMatches(visible, choice: .remove) }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("搜索结果操作")
                    .disabled(waiting || visible.isEmpty)
            } else {
                Button(catalog.all ? "取消全选" : "全选") { catalog.toggleAll() }
                    .disabled(catalog.count == 0).help("作用于整个目录树")
            }
        }
        // CatalogView 的外层 id 绑定目录快照。勾选只更新标记，不重启搜索或重新遍历路径。
        .task(id: term) {
            guard waiting else { return }
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
                let rows = try await catalog.search(term)
                try Task.checkCancellation()
                if catalog.searchTerm == term { result = (term, rows) }
            } catch is CancellationError {
                // 新关键词或新目录已经接管结果。
            } catch { result = (term, []) }
        }
        if waiting {
            ProgressView("正在搜索…").controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: 62)
        } else if visible.isEmpty {
            Text(searching ? "没有匹配的项目" : "此目录为空")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 62)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible, id: \.self) { index in
                        if catalog.items.indices.contains(index) {
                            entry(index, searching: searching)
                        }
                    }
                }
            }
            .id(searching ? catalog.query : catalog.folder)
            .frame(height: min(204, CGFloat(visible.count) * 34))
        }
    }

    private func entry(_ index: Int, searching: Bool) -> some View {
        let member = catalog.items[index]
        let title = searching ? member.path : (member.path as NSString).lastPathComponent
        let mark = catalog.mark(index)
        let glyph = mark == .all ? "checkmark.square.fill" : mark == .partial ? "minus.square.fill" : "square"
        return HStack(spacing: 9) {
            Button {
                if !member.isDirectory { select(index) }
                catalog.toggle(index)
            } label: {
                Image(systemName: glyph).font(.system(size: 15))
                    .foregroundStyle(mark == .none ? Color.secondary : Color.accentColor)
            }
            .buttonStyle(.plain).accessibilityLabel("选择 " + title)
            .accessibilityValue(mark == .none ? "未选中" : mark == .partial ? "部分选中" : "已选中")
            Button {
                if member.isDirectory {
                    catalog.enter(index)
                } else {
                    select(index)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: member.isDirectory ? "folder.fill" : "doc")
                        .foregroundStyle(member.isDirectory ? Color.accentColor : Color.secondary)
                        .frame(width: 18)
                    Text(title).lineLimit(1).truncationMode(.middle)
                    if member.encrypted { Image(systemName: "lock.fill").foregroundStyle(.secondary).font(.caption) }
                    Spacer()
                    if member.isDirectory {
                        Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.caption)
                    } else {
                        Text(ByteCountFormatter.string(fromByteCount: member.size, countStyle: .file))
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(member.path)
            if !member.isDirectory {
                Button { look(index) } label: { Image(systemName: "eye").frame(width: 20, height: 22) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("快速查看 " + title).help("快速查看")
            }
            Image(systemName: "line.3.horizontal")
                .frame(width: 24, height: 26).foregroundStyle(.secondary)
                .overlay { drag(member) }
        }.padding(.horizontal, 5).frame(height: 34)
            .background(Color.accentColor.opacity(focused == index ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 6))
    }
}
