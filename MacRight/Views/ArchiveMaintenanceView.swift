import SwiftUI
import AppKit

@MainActor
struct ArchiveMaintenanceView: View {
    @ObservedObject private var grants = ArchiveFolderGrants.shared
    @State private var interrupted: [ArchiveScratch.Record] = []
    @State private var candidate: ArchiveScratch.Record?
    @State private var busy = false
    @State private var message = ""
    @State private var warning = ""
    @State private var clear = false

    var body: some View {
        Section("目录授权") {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("已记住的目录 · \(grants.count)")
                    Text("双击、预览提取和右键解压可复用同一目录的授权。移除记录不会删除文件。")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("清除全部…") { clear = true }.disabled(grants.count == 0)
                Button("添加目录…", action: add)
            }
            ForEach(grants.paths, id: \.self) { path in
                HStack {
                    Label(path, systemImage: "folder").lineLimit(1).truncationMode(.middle).help(path)
                    Spacer()
                    Button("移除授权") { grants.remove(path); warning = "" }.fixedSize()
                }
            }
            if !warning.isEmpty { Text(warning).font(.callout).foregroundStyle(.red) }
        }
        .alert("清除已记住的目录？", isPresented: $clear) {
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) { grants.clear(); warning = "" }
        } message: { Text("仅移除保存的授权记录，目录和文件均会保留。") }
        Section("临时文件") {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(interrupted.isEmpty ? "没有待清理的记录" : "\(interrupted.count) 项中断的任务")
                    Text("自动清理应用私有临时目录。其他位置仅列出已登记的中断任务，清理前会复核文件身份。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("重新检查") { refresh() }.disabled(busy)
            }
            ForEach(interrupted) { record in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(record.directory.path).lineLimit(1).truncationMode(.middle).help(record.directory.path)
                        Text(record.created.formatted()).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("清理…") { candidate = record }.disabled(busy)
                }
            }
            if !message.isEmpty {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .onAppear { refresh() }
        .alert(item: $candidate) { record in
            Alert(title: Text("清理中断任务的临时文件？"),
                  message: Text("仅清理以下临时目录中的内容，源文件和已生成的结果会保留。\n\(record.directory.path)"),
                  primaryButton: .destructive(Text("清理")) { clean(record) },
                  secondaryButton: .cancel(Text("取消")))
        }
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "记住此目录"
        panel.message = "选择一个常用的解压目录。最多记住 24 个目录。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try grants.add(url); warning = "" }
        catch { warning = error.localizedDescription }
    }

    private func refresh() {
        guard !busy else { return }
        busy = true
        message = ""
        Task {
            interrupted = await Task.detached(priority: .utility) { ArchiveScratch.shared.interrupted() }.value
            busy = false
        }
    }

    private func clean(_ record: ArchiveScratch.Record) {
        guard !busy else { return }
        var scope: ArchiveDirectoryAccess?
        if !FileManager.default.isWritableFile(atPath: record.parent.path) {
            scope = grants.resolve(record.parent)
            if scope == nil {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.directoryURL = record.parent
                panel.prompt = "确认临时目录位置"
                panel.message = "请选择原保存位置“\(record.parent.path)”以确认访问。"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                guard url.standardizedFileURL.path == record.parent.standardizedFileURL.path else {
                    message = "保存位置不匹配，未清理任何文件。"; return
                }
                scope = ArchiveDirectoryAccess(url)
            }
        }
        busy = true
        Task {
            defer { busy = false; withExtendedLifetime(scope) {} }
            do {
                try await Task.detached(priority: .utility) { try ArchiveScratch.shared.clean(record) }.value
                interrupted.removeAll { $0.id == record.id }
                message = "已清理此任务的暂存记录。"
            } catch {
                message = "未能清理。请确认原磁盘已接入、目录未更换且任务未运行。\n" + error.localizedDescription
            }
        }
    }
}
