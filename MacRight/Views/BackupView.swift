import SwiftUI
import UniformTypeIdentifiers

struct BackupView: View {
    @EnvironmentObject private var store: MenuStore
    @State private var pending: Replacement?
    @State private var confirm = false

    private enum Replacement {
        case package(URL), snapshot(Snapshot), defaults

        var title: String {
            switch self {
            case .package(let url): return "导入“\(url.lastPathComponent)”？"
            case .snapshot(let record): return "恢复 \(record.date.formatted()) 的备份？"
            case .defaults: return "重建默认配置？"
            }
        }
    }

    private func ask(_ change: Replacement) {
        pending = change
        confirm = true
    }

    private func apply(_ change: Replacement) {
        switch change {
        case .package(let url):
            store.transfer("导入") { prefs, old in
                try prefs.importPackage(from: url, previous: old)
            }
        case .snapshot(let record):
            store.transfer("恢复") { prefs, old in try prefs.restore(record, previous: old) }
        case .defaults:
            store.transfer("重建") { prefs, old in try prefs.replace(with: Configuration(), previous: old) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !store.notice.isEmpty {
                Label(store.notice, systemImage: store.locked ? "exclamationmark.triangle" : "info.circle")
                    .foregroundStyle(store.locked ? .orange : .secondary).textSelection(.enabled)
            }
            HStack(spacing: 10) {
                metric("菜单项", store.config.entries.filter { $0.kind != .group }.count, "list.bullet")
                metric("自定义模板", store.config.templates.count, "doc.on.doc")
                metric("自定义应用", store.config.entries.filter { $0.kind == .application }.count, "app")
            }
            HStack {
                Button("导出配置…", action: exportFile).buttonStyle(.borderedProminent).disabled(store.locked)
                Button("导入配置…", action: importFile)
                Button("检查并修复") { store.inspect() }
                Spacer()
                if store.locked {
                    Button("重建默认配置…") { ask(.defaults) }
                }
                Button {
                    if let root = Preferences.shared.root { NSWorkspace.shared.open(root) }
                } label: { Image(systemName: "folder") }.help("打开配置目录")
            }
            Divider()
            HStack {
                Toggle("自动备份", isOn: store.binding(\.automaticBackup)).toggleStyle(.switch)
                Spacer()
                Picker("保留最近", selection: store.binding(\.backupLimit)) {
                    ForEach([5, 10, 20, 50], id: \.self) { Text("\($0) 份").tag($0) }
                }.fixedSize()
            }.disabled(store.locked)
            Text("每次修改前保存历史版本。关闭后仍保留最近可用副本，导入和恢复前也会备份。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text("历史备份").font(.headline)
                Spacer()
                Text("\(store.history.count) 份").foregroundStyle(.secondary)
            }
            List(store.history) { record in
                HStack {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(Color.accentColor)
                    Text(record.date.formatted(date: .numeric, time: .standard)).monospacedDigit()
                    Spacer()
                    Button("恢复…") { ask(.snapshot(record)) }.buttonStyle(.bordered)
                }.padding(.vertical, 4)
            }
            .listStyle(.inset)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay { if store.history.isEmpty { Text("更改设置后，历史版本会显示在这里。").foregroundStyle(.secondary) } }
        }
        .alert(pending?.title ?? "", isPresented: $confirm, presenting: pending) { change in
            Button("取消", role: .cancel) {}
            Button("继续", role: .destructive) { apply(change) }
        } message: { _ in
            Text("将替换当前菜单、模板和偏好设置。替换前保存当前配置，已创建的文件不受影响。请只导入可信来源的备份。")
        }
    }

    private func metric(_ title: String, _ value: Int, _ symbol: String) -> some View {
        HStack {
            Image(systemName: symbol).foregroundStyle(Color.accentColor)
            Text(title)
            Spacer()
            Text(store.locked ? "—" : String(value)).font(.title2.bold())
        }.padding(12).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "MacRight-Plus-\(Date().formatted(.iso8601.year().month().day())).macright"
        panel.prompt = "导出"
        panel.message = "备份包含模板原文，请妥善保管。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        store.transfer("导出") { prefs, config in
            try prefs.exportPackage(config, to: url)
            return nil
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.prompt = "选择备份"
        if let type = UTType(filenameExtension: "macright") { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        ask(.package(url))
    }
}
