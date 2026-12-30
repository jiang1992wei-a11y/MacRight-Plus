import SwiftUI
import AppKit

extension ArchiveFormat {
    var canSplit: Bool { self == .zip || self == .seven }
    var availableLevels: [ArchiveLevel] {
        switch self {
        case .zip, .seven: return ArchiveLevel.allCases
        case .tar: return [.store]
        default: return [.fast, .normal, .maximum]
        }
    }
}

func archiveLocationLabel(_ key: String) -> String {
    switch key {
    case "desktop": return "桌面"
    case "downloads": return "下载"
    case "choose": return "每次询问"
    default: return "原文件所在目录"
    }
}

@MainActor
struct ArchiveView: View {
    @ObservedObject var model: ArchiveModel
    @ObservedObject var browser: ArchiveBrowser
    @State private var confirmISO = false
    init(model: ArchiveModel) {
        self.model = model
        browser = model.browser
    }
    @Environment(\.scenePhase) private var scenePhase
    @State private var revealPassword = false
    @State private var proposedFormat: ArchiveFormat?
    @State private var pickingDestination = false
    @State private var advanced = false
    @State private var showSelection = false
    @State private var customSize = false
    @State private var sizeText = ""
    private enum Field { case password, confirmation }
    @FocusState private var focused: Field?

    private var sourceDirectory: URL? { model.inputs.first?.deletingLastPathComponent() }
    private var destination: URL? { model.destination ?? sourceDirectory }
    private var sourceIcon: String {
        if model.mode == .browseImage { return "opticaldisc" }
        if model.extracting || model.mode == .convert { return "doc.zipper" }
        if model.inputs.count > 1 { return "doc.on.doc.fill" }
        guard let first = model.inputs.first else { return "archivebox.fill" }
        return first.hasDirectoryPath ? "folder.fill" : "doc.fill"
    }

    private var sourceTitle: String {
        if model.inputs.count > 1 {
            return model.extracting ? "已选择 \(model.inputs.count) 个压缩包" : "已选择 \(model.inputs.count) 个项目"
        }
        if let first = model.inputs.first { return first.lastPathComponent }
        if model.mode == .browseImage { return "将磁盘映像拖到这里" }
        return model.extracting || model.mode == .convert ? "将压缩包拖到这里" : "将文件或文件夹拖到这里"
    }
    private var sourceDetail: String {
        if model.inputs.count > 1 {
            let names = model.inputs.prefix(3).map(\.lastPathComponent).joined(separator: "、")
            return model.inputs.count > 3 ? names + " 等" : names
        }
        if let sourceDirectory { return sourceDirectory.path }
        if model.mode == .browseImage { return "选择 DMG 或 ISO，查看内容、验证或挂载。" }
        if model.mode == .makeImage { return "将同一目录中的项目打包成 DMG 或 ISO。" }
        if model.mode.single { return "选择一个压缩包，分卷包请选择首卷（.001）。" }
        return model.extracting ? "可多选压缩包。分卷文件请选择首卷（.001）。" : "自动识别压缩、解压或浏览映像，也可以从访达多选。"
    }

    private var modes: [ArchiveMode] {
        model.mode.image ? [.makeImage, .browseImage] : [.pack, .unpack, .preview, .convert]
    }

    var body: some View {
        VStack(spacing: 14) {
            Picker("操作", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                ForEach(modes, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    source
                    if model.mode.browser && !model.inputs.isEmpty {
                        panel { ArchiveBrowserView(model: model, browser: browser) }
                    }
                    panel {
                        if model.mode == .makeImage {
                            imageOptions
                        } else if model.mode == .convert {
                            row("原包密码") {
                                SecureField("可选，原压缩包加密时使用", text: $model.sourcePassword)
                                    .accessibilityLabel("原包密码").frame(maxWidth: 420)
                            }
                            Divider()
                            compressionOptions
                            Text(model.encrypted ? "新压缩包使用下方设置的新密码。" : "新压缩包不会沿用原密码。如需加密，请开启密码保护。")
                                .font(.callout).foregroundStyle(.secondary)
                        } else if model.mode == .unpack || model.mode == .preview {
                            extractionOptions
                        } else if model.mode == .pack {
                            compressionOptions
                        }
                        if model.mode != .browseImage { Divider() }
                        location
                    }
                    if model.mode == .unpack {
                        extractionPassword
                    } else if !model.extracting {
                        encryption
                        if !model.mode.image { advancedOptions }
                    }
                }
                .padding(2)
            }
            if !validationError.isEmpty {
                Label(validationError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).textSelection(.enabled)
                    .lineLimit(3).help(validationError)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            actions
        }
        .disabled(model.choosingOutput || pickingDestination)
        .onAppear { resetEditingState() }
        .onDisappear { revealPassword = false }
        .onChange(of: scenePhase) { if $0 != .active { revealPassword = false } }
        .onChange(of: model.revision) { _ in resetEditingState() }
        .alert("改用 ISO 并关闭密码保护？", isPresented: $confirmISO) {
            Button("取消", role: .cancel) {}
            Button("改用 ISO") { model.encrypted = false; model.clearPasswords(); model.imageFormat = "ISO" }
        } message: { Text("ISO 不支持加密，已输入的密码会清空。") }
        .alert("切换压缩格式？", isPresented: Binding(
            get: { proposedFormat != nil }, set: { if !$0 { proposedFormat = nil } }
        ), presenting: proposedFormat) { format in
            Button("取消", role: .cancel) {}
            Button("改用 \(format.rawValue)") { model.setFormat(format) }
        } message: { format in
            Text(changeWarning(format))
        }
    }

    private func resetEditingState() {
        confirmISO = false
        proposedFormat = nil
        revealPassword = false
        showSelection = false
        advanced = model.split
        customSize = !volumeSizes.contains(model.splitMB)
        sizeText = String(model.splitMB)
        focused = nil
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
            if model.inputs.count > 1 {
                Button("查看列表") { showSelection = true }
                    .fixedSize()
                    .popover(isPresented: $showSelection) {
                        List(model.inputs, id: \.self) { url in
                            Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "doc")
                                .lineLimit(1).truncationMode(.middle).help(url.path)
                        }
                        .frame(width: 340, height: min(CGFloat(model.inputs.count) * 30 + 20, 300))
                    }
            }
            Button(action: chooseSource) {
                Label(model.inputs.isEmpty ? "选择…" : "重新选择…", systemImage: "folder")
            }
            .fixedSize()
        }
        .frame(minHeight: 46)
        .padding(model.inputs.isEmpty ? 14 : 0)
        .background {
            if model.inputs.isEmpty {
                RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.045))
                    .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.45), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])) }
            }
        }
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

    @ViewBuilder private var imageOptions: some View {
        row("映像名称") {
            HStack(spacing: 6) {
                TextField("不含扩展名", text: $model.name).accessibilityLabel("映像名称")
                Text(suffix).foregroundStyle(.secondary).fixedSize()
            }.frame(maxWidth: 420)
        }
        Divider()
        row("映像格式") {
            Picker("映像格式", selection: Binding(get: { model.imageFormat }, set: { next in
                if next == "ISO" && model.encrypted { confirmISO = true }
                else { model.imageFormat = next }
            })) {
                Text("DMG").tag("DMG")
                Text("ISO").tag("ISO")
            }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 310)
        }
        Divider()
        if model.imageFormat == "DMG" {
            row("映像类型") {
                Picker("映像类型", selection: $model.imageMode) {
                    Text("压缩只读").tag("compressed")
                    Text("只读").tag("readonly")
                    Text("读写").tag("readwrite")
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 310)
            }
            if model.imageMode == "readwrite" {
                Text("读写映像额外预留 64 MiB 空间。").font(.callout).foregroundStyle(.secondary)
            }
        } else {
            row("文件系统") { Text("ISO 9660 + Joliet · 只读数据光盘").foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var compressionOptions: some View {
        if model.inputs.count > 1 {
            row("打包方式") {
                Picker("打包方式", selection: $model.separate) {
                    Text("合并压缩").tag(false)
                    Text("分别压缩").tag(true)
                }.labelsHidden().pickerStyle(.segmented)
            }
            Divider()
        }
        if !model.separate || model.inputs.count <= 1 {
            row("文件名称") {
                HStack(spacing: 6) {
                    TextField("不含扩展名", text: $model.name).accessibilityLabel("压缩包名称")
                    Text(suffix).foregroundStyle(.secondary).fixedSize()
                }.frame(maxWidth: 420)
            }
            Divider()
        }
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

    private var availableLevels: [ArchiveLevel] { model.format.availableLevels }

    private func changeFormat(_ format: ArchiveFormat) {
        guard model.format != format else { return }
        if (model.encrypted && (!format.supportsEncryption || (model.format == .seven && model.hideNames)))
            || (model.split && !format.canSplit) {
            proposedFormat = format
        } else {
            model.setFormat(format)
        }
    }

    private func changeWarning(_ format: ArchiveFormat) -> String {
        if format.supportsEncryption { return "ZIP 会加密文件内容，但包内文件名仍然可见。" }
        let encryption = model.encrypted ? "新压缩包将不加密，已输入的密码会清空。" : ""
        let split = model.split ? "分卷压缩将关闭。" : ""
        return encryption + split
    }

    @ViewBuilder private var extractionOptions: some View {
        if model.mode == .unpack && model.inputs.count == 1 {
            row("压缩包") {
                Button("查看压缩包内容") { model.setMode(.preview) }
                Button("测试完整性", action: model.testArchive)
            }
            Divider()
        }
        row("解压方式") {
            Picker("解压方式", selection: $model.here) {
                Text("同名文件夹").tag(false)
                Text("当前位置").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
        }
        if !model.here {
            Divider()
            switchRow("智能解压", detail: "压缩包中只有一个同名文件夹时，避免重复嵌套。", value: $model.smart)
        }
    }

    private var extractionPassword: some View {
        panel {
            if model.inputs.count > 1 {
                switchRow("本批次共用密码", detail: "关闭后，遇到加密文件可在任务中心分别输入密码。",
                          value: $model.reusePassword)
                    .onChange(of: model.reusePassword) { enabled in
                        revealPassword = false
                        if !enabled { model.password = "" }
                        focused = enabled ? .password : nil
                    }
                if model.reusePassword { Divider() }
            }
            if model.inputs.count <= 1 || model.reusePassword {
                passwordRow("解压密码", value: $model.password, placeholder: "可选，加密时会提示输入")
            }
        }
    }

    private var location: some View {
        row("保存位置") {
            HStack(spacing: 8) {
                Text(model.destination?.path ?? archiveLocationLabel(model.location))
                    .lineLimit(1).truncationMode(.middle)
                    .help(model.destination?.path ?? archiveLocationLabel(model.location))
                if model.destination != nil {
                    Button { model.setDestination(nil) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("恢复默认保存位置").accessibilityLabel("恢复默认保存位置")
                }
                Button("更改…", action: chooseDestination).fixedSize()
            }
        }
    }

    private var canEncrypt: Bool { model.mode.image ? model.imageFormat == "DMG" : model.format.supportsEncryption }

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
                if canEncrypt {
                    Toggle("密码保护", isOn: $model.encrypted).toggleStyle(.switch).labelsHidden()
                        .onChange(of: model.encrypted) { enabled in
                            revealPassword = false
                            if !enabled {
                                model.password = ""
                                model.confirmation = ""
                            }
                            focused = enabled ? .password : nil
                        }
                } else if model.mode.image {
                    Button("改用 DMG 加密") {
                        model.imageFormat = "DMG"
                        model.encrypted = true
                        focused = .password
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
            if model.encrypted && canEncrypt {
                Divider()
                passwordRow("密码", value: $model.password, placeholder: "请输入密码")
                passwordRow("确认密码", value: $model.confirmation, placeholder: "再次输入密码", confirm: true)
                if !model.mode.image && model.format == .seven {
                    Divider()
                    row("加密文件名") {
                        Toggle("加密文件名", isOn: $model.hideNames).toggleStyle(.switch).labelsHidden()
                    }
                } else if !model.mode.image {
                    Text("ZIP 密码仅支持可打印的半角 ASCII 字符。需要中文密码时请使用 7Z。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var encryptionHint: String {
        if model.mode.image { return canEncrypt ? "AES-256 · 挂载时需要密码" : "ISO 不支持密码保护。" }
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

    private func switchRow(_ label: String, detail: String, value: Binding<Bool>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).fontWeight(.medium)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle(label, isOn: value).labelsHidden().toggleStyle(.switch)
        }
    }

    private let volumeSizes = [1, 10, 100, 500, 1024, 2048]

    private func volumeLabel(_ size: Int) -> String {
        size % 1024 == 0 ? "\(size / 1024) GiB" : "\(size) MiB"
    }

    private var invalidSize: Bool {
        !model.extracting && model.format.canSplit && model.split && customSize &&
        !(1...65536).contains(Int(sizeText) ?? 0)
    }

    private var validationError: String {
        invalidSize ? "每卷大小须为 1 到 65536 MiB 的整数。" : model.error
    }

    private var advancedSummary: String {
        var parts: [String] = []
        if model.format.canSplit {
            parts.append(model.split ? (invalidSize ? "分卷大小无效" : "每卷 \(volumeLabel(model.splitMB))") : "不分卷")
        }
        parts.append(model.clean ? "过滤 Mac 附加文件" : "保留 Mac 附加文件")
        return parts.joined(separator: " · ")
    }

    private var advancedOptions: some View {
        panel {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { advanced.toggle() }
            } label: {
                HStack {
                    Image(systemName: advanced ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).frame(width: 13)
                    Text("高级选项").fontWeight(.medium)
                    Spacer()
                    Text(advancedSummary).font(.callout).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
                .accessibilityValue(advanced ? "已展开" : "已收起")
            if advanced {
                if model.format.canSplit {
                    Divider()
                    switchRow("分卷压缩", detail: "解压时请将所有分卷放在一起，选择首卷（.001）。", value: $model.split)
                    if model.split {
                        Divider()
                        row("每卷大小") {
                            if customSize {
                                TextField("1–65536", text: $sizeText)
                                    .frame(width: 82).multilineTextAlignment(.trailing)
                                    .accessibilityLabel("自定义每卷大小，单位 MiB")
                                    .onChange(of: sizeText) { text in
                                        if let n = Int(text), (1...65536).contains(n) { model.splitMB = n }
                                    }
                                Text("MiB").foregroundStyle(.secondary)
                            }
                            Picker("每卷大小", selection: Binding(get: { customSize ? 0 : model.splitMB }, set: { size in
                                customSize = size == 0
                                if customSize { sizeText = String(model.splitMB) }
                                else { model.splitMB = size }
                            })) {
                                ForEach(volumeSizes, id: \.self) { Text(volumeLabel($0)).tag($0) }
                                Text("自定义…").tag(0)
                            }.labelsHidden().frame(width: 135)
                        }
                    }
                }
                Divider()
                switchRow("过滤 Mac 附加文件", detail: "跳过 .DS_Store、__MACOSX 和 ._ 开头的文件。", value: $model.clean)
            }
        }
    }

    private var suffix: String {
        if model.mode.image { return "." + model.imageFormat.lowercased() }
        return "." + model.format.suffix + (model.split && model.format.canSplit ? ".001" : "")
    }

    private var outputHint: String {
        guard !model.inputs.isEmpty else { return "保留原文件" }
        if model.mode.browser {
            guard let catalog = browser.catalog else { return "保留原文件" }
            let location = model.mode == .preview && model.here ? "当前位置" : "同名文件夹"
            let amount = catalog.selectedBytes == 0 ? "0 字节" : ByteCountFormatter.string(fromByteCount: catalog.selectedBytes, countStyle: .file)
            return "已选 \(catalog.selected) / \(catalog.count) 项 · \(amount) · \(location)"
        }
        if model.extracting {
            if model.inputs.count > 1 {
                return model.here ? "提取到同一位置 · 重名自动编号" : "分别解压到 \(model.inputs.count) 个同名文件夹"
            }
            return model.here ? "直接解压到所选位置" : "输出 · \(model.name)/"
        }
        if model.separate && model.inputs.count > 1 {
            return "分别生成 \(model.inputs.count) 个\(model.encrypted ? "加密" : "")压缩包 · " + model.format.rawValue
        }
        return (model.encrypted ? "加密输出" : "输出") + " · " + model.name + suffix
    }

    private var startTitle: String {
        if model.mode.browser { return "提取所选项目" }
        if model.mode == .convert { return "开始转换" }
        if model.mode == .makeImage { return "创建映像" }
        if model.extracting { return model.inputs.count > 1 ? "批量解压" : "开始解压" }
        return model.separate && model.inputs.count > 1 ? "分别压缩" : "开始压缩"
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Text(outputHint).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(.secondary).font(.callout).help(outputHint)
            Spacer()
            Button("重置") {
                let mode = model.mode
                model.reset()
                model.setMode(mode)
            }.fixedSize()
            Button(startTitle) { Task { await model.start() } }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(model.inputs.isEmpty || invalidSize ||
                          (model.mode.browser && (browser.catalog?.hasSelection != true || browser.busy || browser.locked != nil)))
                .fixedSize()
        }
    }

    private func chooseSource() {
        let panel = NSOpenPanel()
        panel.prompt = "选择"
        panel.canChooseDirectories = model.mode == .pack || model.mode == .makeImage
        panel.allowsMultipleSelection = !model.mode.single
        if model.mode == .browseImage {
            panel.delegate = ArchivePanelFilter.images
            panel.message = "请选择一个 DMG 或 ISO 映像。"
        } else if !panel.canChooseDirectories {
            panel.delegate = ArchivePanelFilter.shared
            panel.message = model.mode.single ? "请选择一个压缩包，分卷包只需选择 .001 首卷。" : "可选择多个压缩包。分卷文件只需选择首卷（.001）。"
        } else {
            panel.message = "请选择同一目录中的文件或文件夹。"
        }
        if let sourceDirectory { panel.directoryURL = sourceDirectory }
        let revision = model.revision
        guard panel.runModal() == .OK, model.revision == revision else { return }
        model.setInputs(panel.urls)
        if model.mode.browser { model.preview() }
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.prompt = "保存到此处"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = destination
        let revision = model.revision
        pickingDestination = true
        panel.begin { response in
            pickingDestination = false
            guard response == .OK, model.revision == revision, let url = panel.url else { return }
            model.setDestination(url)
        }
    }
}

// 与访达共用复合后缀判断，目录始终允许进入。
private final class ArchivePanelFilter: NSObject, NSOpenSavePanelDelegate {
    static let shared = ArchivePanelFilter(images: false)
    static let images = ArchivePanelFilter(images: true)
    private let imageOnly: Bool
    private init(images: Bool) { imageOnly = images }
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        url.hasDirectoryPath || (imageOnly ? ArchiveRequest.isImage(url) : ArchiveRequest.openSuffix(url) != nil)
    }
}
