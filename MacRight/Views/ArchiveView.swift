import SwiftUI
import AppKit

@MainActor
struct ArchiveView: View {
    @ObservedObject var model: ArchiveModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var revealPassword = false
    @State private var proposedFormat: ArchiveFormat?
    @State private var confirmCancel = false
    private enum Field { case password, confirmation }
    @FocusState private var focused: Field?

    private var sourceDirectory: URL? { model.inputs.first?.deletingLastPathComponent() }
    private var destination: URL? { model.destination ?? sourceDirectory }
    private var sourceIcon: String {
        if model.extracting { return "doc.zipper" }
        if model.inputs.count > 1 { return "doc.on.doc.fill" }
        guard let first = model.inputs.first else { return "archivebox.fill" }
        return first.hasDirectoryPath ? "folder.fill" : "doc.fill"
    }

    private var sourceTitle: String {
        if model.inputs.count > 1 { return "已选择 \(model.inputs.count) 个项目" }
        return model.inputs.first?.lastPathComponent ?? (model.extracting ? "选择压缩包" : "选择文件或文件夹")
    }
    private var sourceDetail: String {
        if model.inputs.count > 1 {
            let names = model.inputs.prefix(3).map(\.lastPathComponent).joined(separator: "、")
            return model.inputs.count > 3 ? names + " 等" : names
        }
        if let sourceDirectory { return sourceDirectory.path }
        return model.extracting ? "支持 ZIP、7Z、RAR 和 TAR 系列。" : "可多选同一目录下的项目，合并成一个压缩包。"
    }

    var body: some View {
        VStack(spacing: 14) {
            if model.phase == .editing {
                Picker("操作", selection: Binding(get: { model.extracting }, set: { model.setExtracting($0) })) {
                    Label("压缩文件", systemImage: "archivebox").tag(false)
                    Label("解压文件", systemImage: "square.and.arrow.down").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    source
                    switch model.phase {
                    case .editing:
                        panel {
                            if model.extracting { extractionOptions } else { compressionOptions }
                            Divider()
                            location
                        }
                        if model.extracting {
                            panel { passwordRow("解压密码", value: $model.password, placeholder: "可选，加密时会提示输入") }
                        } else {
                            encryption
                        }
                    case .password:
                        panel {
                            Label("此压缩包需要密码", systemImage: "lock.fill").font(.headline)
                            Divider()
                            passwordRow("解压密码", value: $model.password, placeholder: "输入密码以继续解压")
                        }
                    case .running, .cancelling: progress
                    case .failed, .finished: result
                    }
                }
                .padding(2)
            }
            if !model.error.isEmpty {
                Label(model.error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).textSelection(.enabled)
                    .lineLimit(3).help(model.error)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            actions
        }
        .onAppear { if model.phase == .password { focused = .password } }
        .onDisappear { revealPassword = false }
        .onChange(of: scenePhase) { if $0 != .active { revealPassword = false } }
        .onChange(of: model.phase) { phase in
            revealPassword = false
            confirmCancel = false
            focused = phase == .password ? .password : nil
        }
        .onChange(of: model.revision) { _ in
            proposedFormat = nil
            confirmCancel = false
            revealPassword = false
        }
        .alert("取消当前任务？", isPresented: $confirmCancel) {
            Button("继续任务", role: .cancel) {}
            Button("取消任务", role: .destructive) { model.cancel() }
        } message: { Text("保留原文件，并清理本次任务的临时文件。") }
        .alert("切换压缩格式？", isPresented: Binding(
            get: { proposedFormat != nil }, set: { if !$0 { proposedFormat = nil } }
        ), presenting: proposedFormat) { format in
            Button("取消", role: .cancel) {}
            Button("改用 \(format.rawValue)") { model.setFormat(format) }
        } message: { format in
            Text(format.supportsEncryption
                 ? "ZIP 会加密文件内容，但包内文件名仍然可见。"
                 : "\(format.rawValue) 不支持密码保护。切换后会清除已输入的密码，生成的压缩包将不加密。")
        }
    }

    private var source: some View {
        HStack(spacing: 12) {
            Image(systemName: sourceIcon)
                .font(.system(size: 30)).foregroundStyle(Color.accentColor).frame(width: 42)
            VStack(alignment: .leading, spacing: 4) {
                Text(sourceTitle).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(sourceDetail).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(sourceDetail)
            }
            Spacer()
            if model.phase == .editing {
                Button(action: chooseSource) {
                    Label(model.inputs.isEmpty ? "选择…" : "重新选择…", systemImage: "folder")
                }.fixedSize()
            }
        }
        .frame(minHeight: 46)
    }

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary) }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(label).fontWeight(.medium).frame(width: 74, alignment: .leading)
            Spacer(minLength: 0)
            content()
        }.frame(minHeight: 24)
    }

    @ViewBuilder private var compressionOptions: some View {
        row("文件名称") {
            HStack(spacing: 6) {
                TextField("不含扩展名", text: $model.name).accessibilityLabel("压缩包名称")
                Text("." + model.format.suffix).foregroundStyle(.secondary).fixedSize()
            }.frame(maxWidth: 420)
        }
        Divider()
        row("压缩格式") {
            Picker("压缩格式", selection: Binding(get: { model.format }, set: { changeFormat($0) })) {
                ForEach(ArchiveFormat.allCases, id: \.self) { format in
                    Text(format.rawValue).tag(format)
                }
            }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 420)
        }
        Divider()
        row("压缩等级") {
            if model.format == .tar {
                Text("仅打包，不压缩").foregroundStyle(.secondary)
            } else {
                Picker("压缩等级", selection: $model.level) {
                    ForEach(availableLevels, id: \.self) { level in
                        Text(level.label).tag(level)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 310)
            }
        }
    }

    private var availableLevels: [ArchiveLevel] {
        switch model.format {
        case .zip, .seven: return ArchiveLevel.allCases
        default: return [.fast, .normal, .maximum]
        }
    }

    private func changeFormat(_ format: ArchiveFormat) {
        guard model.format != format else { return }
        if model.encrypted && (!format.supportsEncryption || (model.format == .seven && model.hideNames)) {
            proposedFormat = format
        } else {
            model.setFormat(format)
        }
    }

    private var extractionOptions: some View {
        row("解压方式") {
            Picker("解压方式", selection: $model.here) {
                Text("同名文件夹").tag(false)
                Text("当前位置").tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 250)
        }
    }

    private var location: some View {
        row("保存位置") {
            HStack(spacing: 8) {
                Text(model.destination?.path ?? "原文件所在目录")
                    .lineLimit(1).truncationMode(.middle).help(destination?.path ?? "原文件所在目录")
                if model.destination != nil {
                    Button { model.setDestination(nil) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("恢复为原文件所在目录").accessibilityLabel("恢复为原文件所在目录")
                }
                Button("更改…", action: chooseDestination).fixedSize()
            }
        }
    }

    private var encryption: some View {
        panel {
            HStack(spacing: 10) {
                Image(systemName: model.encrypted ? "lock.shield.fill" : "lock.shield")
                    .font(.title2).foregroundStyle(model.encrypted ? Color.green : Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text("密码保护").fontWeight(.medium)
                    Text(encryptionHint).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if model.format.supportsEncryption {
                    Toggle("密码保护", isOn: $model.encrypted).toggleStyle(.switch).labelsHidden()
                        .onChange(of: model.encrypted) { enabled in
                            revealPassword = false
                            if !enabled {
                                model.password = ""
                                model.confirmation = ""
                            }
                            focused = enabled ? .password : nil
                        }
                } else {
                    Button("改用 7Z 加密") {
                        model.setFormat(.seven)
                        model.encrypted = true
                        model.hideNames = true
                        focused = .password
                    }
                }
            }
            if model.encrypted && model.format.supportsEncryption {
                Divider()
                passwordRow("密码", value: $model.password, placeholder: "请输入密码")
                passwordRow("确认密码", value: $model.confirmation, placeholder: "再次输入密码", confirm: true)
                if model.format == .seven {
                    Divider()
                    row("加密文件名") {
                        Toggle("加密文件名", isOn: $model.hideNames).toggleStyle(.switch).labelsHidden()
                    }
                } else {
                    Text("ZIP 密码仅支持可打印的半角 ASCII 字符。需要中文密码时请使用 7Z。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var encryptionHint: String {
        switch model.format {
        case .seven: return "AES-256 · 可隐藏包内文件名"
        case .zip: return "AES-256 · 包内文件名仍然可见"
        default: return "此格式不支持密码保护。"
        }
    }

    private func passwordRow(_ label: String, value: Binding<String>, placeholder: String, confirm: Bool = false) -> some View {
        row(label) {
            HStack(spacing: 6) {
                Group {
                    if revealPassword {
                        TextField(placeholder, text: value).disableAutocorrection(true)
                    } else {
                        SecureField(placeholder, text: value)
                    }
                }
                .accessibilityLabel(label)
                .focused($focused, equals: confirm ? .confirmation : .password)
                if confirm {
                    Color.clear.frame(width: 22, height: 1)
                } else {
                    Button { revealPassword.toggle() } label: {
                        Image(systemName: revealPassword ? "eye.slash" : "eye").frame(width: 22)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(revealPassword ? "隐藏密码" : "显示密码")
                }
            }.frame(maxWidth: 420)
        }
    }

    private var progress: some View {
        panel {
            HStack {
                Text(model.phase == .cancelling ? "正在取消…" : (model.extracting ? "正在解压…" : "正在压缩…"))
                    .font(.headline)
                Spacer()
                if model.progress >= 0 {
                    Text(model.progress, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().foregroundStyle(Color.accentColor)
                }
            }
            ProgressView(value: model.progress < 0 ? nil : model.progress).progressViewStyle(.linear)
            if !model.status.isEmpty {
                Text(model.status).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
        }
    }

    private var result: some View {
        panel {
            Label(model.phase == .finished ? "任务已完成" : "任务未完成",
                  systemImage: model.phase == .finished ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.headline).foregroundStyle(model.phase == .finished ? Color.green : Color.orange)
            if !model.status.isEmpty { Text(model.status).foregroundStyle(.secondary) }
            if let first = model.results.first {
                Text(first.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                if model.results.count > 1 { Text("共 \(model.results.count) 个项目").foregroundStyle(.secondary) }
            }
        }
    }

    private var outputHint: String {
        guard !model.inputs.isEmpty else { return "保留原文件" }
        if model.extracting { return model.here ? "直接解压到所选位置" : "在所选位置创建同名文件夹" }
        return (model.encrypted ? "加密输出" : "输出") + " · " + model.name + "." + model.format.suffix
    }

    private var actions: some View {
        HStack(spacing: 10) {
            switch model.phase {
            case .editing:
                Text(outputHint).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).font(.callout).help(outputHint)
                Spacer()
                Button("重置", action: model.reset).fixedSize()
                Button(model.extracting ? "开始解压" : "开始压缩", action: model.start)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.inputs.isEmpty).fixedSize()
            case .password:
                Spacer()
                Button("返回", action: model.edit)
                Button("解锁并解压", action: model.start)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.password.isEmpty)
            case .running, .cancelling:
                Spacer()
                Button("取消任务") { confirmCancel = true }.disabled(model.phase == .cancelling)
            case .failed, .finished:
                Spacer()
                Button("新建任务", action: model.reset)
                if model.phase == .finished && !model.results.isEmpty {
                    Button("在访达中显示", action: model.reveal).buttonStyle(.borderedProminent)
                } else {
                    Button("返回编辑", action: model.edit).buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func chooseSource() {
        let panel = NSOpenPanel()
        panel.prompt = "选择"
        panel.message = model.extracting ? "请选择一个压缩包。" : "请选择同一目录中的文件或文件夹。"
        panel.canChooseDirectories = !model.extracting
        panel.allowsMultipleSelection = !model.extracting
        if model.extracting { panel.delegate = ArchivePanelFilter.shared }
        if let sourceDirectory { panel.directoryURL = sourceDirectory }
        let revision = model.revision
        guard panel.runModal() == .OK, model.revision == revision else { return }
        model.setInputs(panel.urls)
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.prompt = "保存到此处"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = destination
        let revision = model.revision
        guard panel.runModal() == .OK, model.revision == revision, let url = panel.url else { return }
        model.setDestination(url)
    }
}

// 与访达共用复合后缀判断，目录始终允许进入。
private final class ArchivePanelFilter: NSObject, NSOpenSavePanelDelegate {
    static let shared = ArchivePanelFilter()
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        url.hasDirectoryPath || ArchiveRequest.isArchive(url)
    }
}
