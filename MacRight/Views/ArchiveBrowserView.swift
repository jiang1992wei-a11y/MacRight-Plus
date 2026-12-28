import SwiftUI
import AppKit

struct ArchiveBrowserView: View {
    @ObservedObject var model: ArchiveModel
    @ObservedObject var browser: ArchiveBrowser
    private var image: Bool { model.mode == .browseImage }
    private var mounted: Bool { !browser.mounts.isEmpty }

    var body: some View {
        HStack(spacing: 10) {
            Label(image ? (mounted ? "已挂载" : "磁盘映像") : "压缩包内容",
                  systemImage: image ? "externaldrive" : "archivebox")
                .font(.headline)
            if let size = browser.size {
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .foregroundStyle(.secondary).font(.callout)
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
            }))
                .disabled(browser.busy).id(catalog.id)
            if catalog.mountedRoot != nil {
                Text("仅提取普通文件与文件夹，跳过链接、特殊文件和系统卷元数据。")
                    .font(.callout).foregroundStyle(.secondary)
            } else if catalog.containsEncryptedFiles {
                Label("包含加密文件。提取时可在任务中心输入密码。", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

private struct CatalogView: View {
    @Binding var catalog: ArchiveCatalog
    @State private var result: (term: String, rows: [Int])?

    var body: some View {
        let term = catalog.searchTerm
        let searching = !term.isEmpty
        let waiting = searching && result?.term != term
        let visible = searching ? (result?.rows ?? []) : catalog.folderContents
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
            Button(catalog.all ? "取消全选" : "全选") { catalog.toggleAll() }
                .disabled(catalog.count == 0).help("作用于整个目录树")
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
            Button { catalog.toggle(index) } label: {
                Image(systemName: glyph).font(.system(size: 15))
                    .foregroundStyle(mark == .none ? Color.secondary : Color.accentColor)
            }
            .buttonStyle(.plain).accessibilityLabel("选择 " + title)
            .accessibilityValue(mark == .none ? "未选中" : mark == .partial ? "部分选中" : "已选中")
            Button {
                if member.isDirectory {
                    catalog.enter(index)
                } else {
                    catalog.toggle(index)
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
        }.padding(.horizontal, 5).frame(height: 34)
    }
}
