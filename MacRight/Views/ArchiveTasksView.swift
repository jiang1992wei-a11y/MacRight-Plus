import SwiftUI

@MainActor
struct ArchiveTasksView: View {
    @ObservedObject var queue: ArchiveQueue
    let newTask: () -> Void
    @State private var passwordTask: ArchiveTask?

    private var needsPassword: UUID? {
        queue.tasks.first { !$0.showProgressPanel && $0.phase == .password && $0.batchCount == 1 }?.id
    }

    var body: some View {
        let ongoing = queue.tasks.filter { !$0.phase.terminal }
        let recent = queue.tasks.filter { $0.phase.terminal }
        VStack(spacing: 14) {
            if queue.upgrading {
                HStack {
                    Label("任务结束后将退出并升级，请继续暂停的任务或输入密码。", systemImage: "clock")
                    Spacer()
                    Button("取消升级") { queue.setUpgrading(false) }
                }.padding(10).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
            HStack {
                Text(ongoing.isEmpty ? "没有进行中的任务" : "\(ongoing.count) 项待处理")
                    .fontWeight(.medium)
                Text("·  最多同时运行 \(queue.limit) 项").foregroundStyle(.secondary)
                Spacer()
                Button(action: newTask) { Label("新建任务", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).disabled(queue.upgrading)
            }
            ArchiveBulkControls(queue: queue)
            if queue.tasks.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "archivebox").font(.system(size: 36)).foregroundStyle(Color.accentColor)
                    Text("还没有压缩或解压任务").font(.headline)
                    Text("在访达中右击文件或文件夹，也可以从这里新建任务。")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    // 两个分区各自维护行身份，避免同一任务完成后复用原来的进度行。
                    VStack(alignment: .leading, spacing: 10) {
                        if !ongoing.isEmpty {
                            Text("进行中").font(.headline)
                            LazyVStack(spacing: 10) {
                                ForEach(ongoing) { task in
                                    ArchiveTaskRow(task: task, queue: queue) { passwordTask = task }
                                }
                            }
                        }
                        if !recent.isEmpty {
                            HStack {
                                Text("最近任务").font(.headline)
                                Text("最多 \(ArchiveQueue.historyLimit) 项").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("清除记录") { queue.clearCompleted() }
                                    .buttonStyle(.link)
                                    .help("清除已结束的任务记录，保留文件")
                            }.padding(.top, ongoing.isEmpty ? 0 : 8)
                            LazyVStack(spacing: 10) {
                                ForEach(recent) { task in
                                    ArchiveTaskRow(task: task, queue: queue) { passwordTask = task }
                                }
                            }
                        }
                    }
                    .padding(2)
                }
            }
        }
        .onAppear { promptIfNeeded() }
        .onChange(of: needsPassword) { _ in promptIfNeeded() }
        .sheet(item: $passwordTask) { task in
            ArchivePasswordView(queue: queue, task: task)
        }
    }

    private func promptIfNeeded() {
        guard passwordTask == nil, let id = needsPassword else { return }
        passwordTask = queue.tasks.first { $0.id == id }
    }
}

// 任务中心和菜单栏共用同一套可用性与确认逻辑。确认只覆盖点按钮时看到的任务。
@MainActor
struct ArchiveBulkControls: View {
    @ObservedObject var queue: ArchiveQueue
    private struct Confirmation {
        let cancelling: Bool
        let attempts: Set<UUID>
    }
    @State private var pending: Confirmation?
    @State private var skipped = Set<UUID>()

    private func attempts(cancelling: Bool) -> Set<UUID> {
        Set(queue.tasks.lazy.filter { cancelling ? $0.canCancel : $0.phase == .failed }.map(\.attempt))
    }

    var body: some View {
        let canPause = queue.tasks.contains(where: \.canPause)
        let canResume = queue.tasks.contains { $0.phase == .paused }
        let cancellable = queue.tasks.contains(where: \.canCancel)
        let failed = queue.tasks.contains { $0.phase == .failed }
        let ids = pending.map { $0.attempts.intersection(attempts(cancelling: $0.cancelling)) } ?? []
        if cancellable || failed {
            VStack(alignment: .leading, spacing: 8) {
                if let pending, !ids.isEmpty {
                    Text(pending.cancelling ? "取消这 \(ids.count) 项任务？原文件和已完成的结果会保留。"
                                            : "重试这 \(ids.count) 项失败任务？加密任务需分别输入密码。")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("返回") { self.pending = nil }
                        Button(pending.cancelling ? "确认取消" : "确认重试",
                               role: pending.cancelling ? .destructive : nil) {
                            if pending.cancelling { queue.cancelAll(attempts: ids) }
                            else {
                                queue.retryFailed(attempts: ids)
                                skipped = ids.intersection(attempts(cancelling: false))
                            }
                            self.pending = nil
                        }.disabled(ids.isEmpty || (!pending.cancelling && queue.upgrading))
                    }
                } else {
                    HStack(spacing: 7) {
                        if cancellable {
                            Button("全部暂停") { queue.pauseAll() }
                                .disabled(!canPause || queue.upgrading)
                                .help("暂停排队和运行中的任务。正在创建的磁盘映像会继续处理。")
                            Button("全部继续") { queue.resumeAll() }.disabled(!canResume)
                            Button("全部取消…", role: .destructive) {
                                pending = Confirmation(cancelling: true, attempts: attempts(cancelling: true))
                            }
                        }
                        if failed {
                            Button("重试失败项…") {
                                skipped.removeAll()
                                pending = Confirmation(cancelling: false, attempts: attempts(cancelling: false))
                            }.disabled(queue.upgrading)
                        }
                    }
                    let unresolved = skipped.isEmpty ? 0 : skipped.intersection(attempts(cancelling: false)).count
                    if unresolved > 0 {
                        Text("有 \(unresolved) 项未重新提交，请在任务中心检查原文件和目录权限。")
                            .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onDisappear { pending = nil; skipped.removeAll() }
        }
    }
}

@MainActor
private struct ArchiveTaskRow: View {
    let task: ArchiveTask
    let queue: ArchiveQueue
    let requestPassword: () -> Void
    @State private var confirmCancel = false

    private var phaseLabel: String {
        switch task.phase {
        case .waiting: return "等待中"
        case .running:
            if task.testing { return "测试中" }
            if task.converting { return "转换中" }
            if task.imageCreation { return "创建中" }
            return task.extracting ? "提取中" : "压缩中"
        case .paused: return "已暂停"
        case .cancelling: return "正在取消"
        case .password: return "等待密码"
        case .cancelled: return "已取消"
        case .failed: return "失败"
        case .finished: return task.testing ? "完整性测试通过" : "已完成"
        }
    }

    private var color: Color {
        switch task.phase {
        case .finished: return .green
        case .failed: return .red
        case .paused, .password: return .orange
        case .running: return .accentColor
        default: return .secondary
        }
    }

    private var symbol: String {
        switch task.phase {
        case .waiting: return "clock"
        case .running: return task.extracting ? "square.and.arrow.down" : "archivebox"
        case .paused: return "pause.fill"
        case .cancelling, .cancelled: return "xmark"
        case .password: return "lock.fill"
        case .failed: return "exclamationmark.triangle"
        case .finished: return "checkmark"
        }
    }

    private var outputTitle: String {
        guard task.phase == .finished, !task.extracting, let first = task.results.first else { return task.title }
        return first.lastPathComponent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 11) {
                Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                    .frame(width: 33, height: 33)
                    .foregroundStyle(color)
                    .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(outputTitle).font(.headline).lineLimit(1).truncationMode(.middle)
                            .help(outputTitle)
                        if task.encrypted {
                            Image(systemName: "lock.fill").foregroundStyle(.secondary)
                                .font(.callout).accessibilityLabel("密码保护")
                        }
                    }
                    HStack(spacing: 6) {
                        Text(phaseLabel).fontWeight(.medium).fixedSize()
                        Text(task.detail).lineLimit(1).truncationMode(.middle).help(task.detail)
                    }.font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                HStack(spacing: 8) { actions }.fixedSize()
            }
            if task.phase == .running || task.phase == .paused || task.phase == .cancelling {
                let displayed = task.displayedProgress
                if task.phase != .paused || displayed >= 0 {
                    ProgressView(value: displayed < 0 ? nil : displayed)
                        .progressViewStyle(.linear).tint(color)
                        .accessibilityLabel(outputTitle + "进度")
                }
                HStack {
                    Text(task.stats).lineLimit(2)
                    Spacer()
                    if displayed >= 0 {
                        Text(displayed, format: .percent.precision(.fractionLength(0)))
                            .fontWeight(.semibold)
                    }
                }
                .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                if !task.spaceWarning.isEmpty {
                    Label(task.spaceWarning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !task.error.isEmpty {
                Text(task.error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if task.phase == .finished, let result = task.results.first {
                HStack {
                    Text(result.path).truncationMode(.middle).lineLimit(1).help(result.path).textSelection(.enabled)
                    Spacer()
                    if task.results.count > 1 { Text("共 \(task.results.count) 项").fixedSize() }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary) }
        .alert("取消此任务？", isPresented: $confirmCancel) {
            Button("返回", role: .cancel) {}
            Button("取消任务", role: .destructive) { queue.cancel(task.id) }
        } message: {
            Text("将停止处理“\(task.title)”并清理临时文件，原文件会保留。")
        }
    }

    @ViewBuilder private var actions: some View {
        switch task.phase {
        case .running, .waiting:
            if task.canPause { iconButton("暂停", symbol: "pause.fill") { queue.pause(task.id) }.disabled(queue.upgrading) }
        case .paused:
            iconButton("继续", symbol: "play.fill") { queue.resume(task.id) }
        case .password:
            Button("输入密码…", action: requestPassword).buttonStyle(.borderedProminent)
        case .failed, .cancelled:
            Button { queue.retry(task.id) } label: { Label("重试", systemImage: "arrow.clockwise") }
                .disabled(queue.upgrading)
        case .finished:
            if !task.results.isEmpty {
                Button("在访达中显示") { queue.reveal(task.id) }.buttonStyle(.link)
            }
        case .cancelling: EmptyView()
        }
        if !task.phase.terminal && task.phase != .cancelling {
            iconButton("取消任务", symbol: "xmark") { confirmCancel = true }
        }
    }

    private func iconButton(_ text: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.callout.weight(.medium)).frame(width: 17, height: 17)
        }
        .help(text).accessibilityLabel(text)
    }
}

@MainActor
struct ArchivePasswordView: View {
    @ObservedObject var queue: ArchiveQueue
    let task: ArchiveTask
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var password = ""
    @State private var confirmation = ""
    @State private var reuse = false
    @State private var showPassword = false
    @FocusState private var focused: Bool

    private var current: ArchiveTask? { queue.tasks.first { $0.attempt == task.attempt } }
    private var reading: Bool { task.extracting || task.sourceUnlock || task.testing }
    private var mismatch: Bool { !reading && !password.utf8.elementsEqual(confirmation.utf8) }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label(reading ? "解锁源压缩包" : "重新设置输出密码", systemImage: "lock.fill")
                .font(.title2.weight(.semibold))
            Text(task.title).font(.headline).lineLimit(2).truncationMode(.middle)
            HStack {
                Group {
                    if showPassword {
                        TextField("输入密码", text: $password).disableAutocorrection(true)
                    } else {
                        SecureField("输入密码", text: $password)
                    }
                }.focused($focused).accessibilityLabel("密码")
                Button { showPassword.toggle(); focused = true } label: {
                    Image(systemName: showPassword ? "eye.slash" : "eye").frame(width: 22)
                }.buttonStyle(.plain).accessibilityLabel(showPassword ? "隐藏密码" : "显示密码")
            }
            if task.sourceUnlock && !task.encrypted {
                Text("转换后的压缩包不加密。若要加密，请取消本次任务后在转换选项中设置新密码。")
                    .font(.callout).foregroundStyle(.orange)
            }
            if !reading {
                SecureField("再次输入密码", text: $confirmation).accessibilityLabel("确认密码")
            }
            if task.canSharePassword {
                Toggle("本批次共用密码", isOn: $reuse)
            } else if task.batchCount > 1 {
                Text("批量重试时，请为每项任务分别输入密码。").font(.callout).foregroundStyle(.secondary)
            }
            if mismatch && !confirmation.isEmpty {
                Text("两次输入的密码不一致。").foregroundStyle(.red)
            } else if let error = current?.error, !error.isEmpty {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Spacer()
                Button("稍后输入") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(task.testing ? "解锁并测试" : task.converting ? "继续转换" : reading ? "解锁并解压" : "继续创建") {
                    queue.unlock(task.id, password: password, reuse: reuse)
                    if current?.phase != .password { dismiss() }
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                .disabled(password.isEmpty || mismatch || current?.phase != .password)
            }
        }
        .padding(24).frame(width: 420)
        .onAppear { focused = true }
        .onChange(of: current?.phase) { if $0 != .password { dismiss() } }
        .onDisappear { password = ""; confirmation = "" }
        .onChange(of: scenePhase) { if $0 != .active { showPassword = false } }
    }
}

@MainActor
struct ArchivePreferencesView: View {
    @EnvironmentObject private var store: MenuStore
    @AppStorage(ArchiveMenuBar.preferenceKey) private var showProgressText = false
    private var format: ArchiveFormat { ArchiveFormat(rawValue: store.config.archive.format) ?? .zip }

    private var defaultFormat: Binding<ArchiveFormat> {
        Binding(get: { format }, set: { value in
            store.change { config in
                config.archive.format = value.rawValue
                if value == .tar { config.archive.level = ArchiveLevel.store.rawValue }
                else if !value.canSplit && config.archive.level == ArchiveLevel.store.rawValue {
                    config.archive.level = ArchiveLevel.normal.rawValue
                }
            }
        })
    }

    var body: some View {
        Form {
            ArchiveOpeningView()
            ArchiveMaintenanceView()
            Section("压缩") {
                Picker("默认格式", selection: defaultFormat) {
                    ForEach(ArchiveFormat.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if format == .tar {
                    LabeledContent("默认压缩等级", value: "仅打包，不压缩")
                } else {
                    Picker("默认压缩等级", selection: store.binding(\.archive.level)) {
                        ForEach(format.availableLevels, id: \.self) { Text($0.label).tag($0.rawValue) }
                    }.pickerStyle(.segmented)
                }
                Picker("默认保存位置", selection: store.binding(\.archive.location)) {
                    ForEach(["source", "desktop", "downloads", "choose"], id: \.self) {
                        Text(archiveLocationLabel($0)).tag($0)
                    }
                }
                Toggle("显示快速压缩菜单", isOn: store.binding(\.archive.fast))
                Toggle(isOn: store.binding(\.archive.clean)) {
                    Text("过滤 Mac 附加文件")
                    Text(verbatim: "跳过 .DS_Store、__MACOSX 和 ._ 开头的文件。")
                }
            }
            Section("解压") {
                Picker("默认解压方式", selection: store.binding(\.archive.here)) {
                    Text("同名文件夹").tag(false)
                    Text("当前位置").tag(true)
                }.pickerStyle(.segmented)
                Toggle(isOn: store.binding(\.archive.smart)) {
                    Text("智能解压")
                    Text("解压到同名文件夹时，避免重复嵌套。")
                }
            }
            Section("任务") {
                Picker("并行任务数", selection: store.binding(\.archive.limit)) {
                    ForEach(1...3, id: \.self) { Text("\($0) 项").tag($0) }
                }.pickerStyle(.segmented)
                Toggle("完成后在访达中选中结果", isOn: store.binding(\.archive.selectResults))
                Toggle("任务完成提醒", isOn: store.binding(\.archive.notify))
                Toggle(isOn: $showProgressText) {
                    Text("在菜单栏图标旁显示任务进度")
                    Text("应用运行时始终显示图标。开启后，单个任务显示进度，多项任务显示数量。")
                }
            }
            Label("保留原文件 · 重名自动编号 · 不保存密码", systemImage: "checkmark.shield")
                .font(.callout).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }
}
