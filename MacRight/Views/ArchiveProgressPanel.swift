import AppKit
import Combine
import SwiftUI

/// 独立于设置窗口的轻量任务面板。只有用户需要交互时才请求键盘焦点。
@MainActor
final class ArchiveProgressPanel: NSObject, NSWindowDelegate {
    private let queue: ArchiveQueue
    private let model = ProgressRows()
    private var panel: NSPanel?
    private var subscription: AnyCancellable?
    private var session = ArchivePanelSession()
    private var dismissal: Task<Void, Never>?

    var isVisible: Bool { panel?.isVisible == true }
    var onHide: (() -> Void)?

    init(queue: ArchiveQueue) {
        self.queue = queue
        super.init()
        // 保留等待 -> 完成之间的状态，即使小文件很快完成也能看到反馈。
        subscription = queue.$tasks
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tasks in self?.update(tasks) }
    }

    private func makePanel() -> NSPanel {
        let view = ArchiveProgressList(model: model, queue: queue)
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "MacRight+ · 压缩与解压"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentViewController = host
        panel.delegate = self
        return panel
    }

    private func update(_ tasks: [ArchiveTask]) {
        let rows = session.rows(tasks)
        guard !rows.isEmpty else {
            if !model.rows.isEmpty { hide() }
            return
        }
        let attention = rows.contains { $0.phase == .password || $0.phase == .failed }
        let done = !attention && rows.allSatisfy { $0.phase.terminal }
        if !done {
            dismissal?.cancel()
            dismissal = nil
        }
        let oldHeight = model.height
        let needsPassword = rows.contains { row in
            row.phase == .password && !model.rows.contains { $0.attempt == row.attempt && $0.phase == .password }
        }
        model.rows = rows
        let window = panel ?? makePanel()
        panel = window
        if !window.isVisible || oldHeight != model.height {
            // 首次显示在鼠标所在屏幕右上角。任务数变化时保留用户拖动后的位置。
            let screen = window.isVisible ? window.screen : NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            let visible = (screen ?? NSScreen.main)?.visibleFrame
            let size = CGSize(width: 420, height: model.height)
            var frame = window.frameRect(forContentRect: CGRect(origin: .zero, size: size))
            let corner = window.frame
            let right = window.isVisible ? corner.maxX : (visible?.maxX ?? frame.maxX) - 22
            let top = window.isVisible ? corner.maxY : (visible?.maxY ?? frame.maxY) - 24
            frame.origin = CGPoint(x: right - frame.width, y: top - frame.height)
            window.setFrame(window.constrainFrameRect(frame, to: screen), display: true)
        }
        if !window.isVisible { window.orderFrontRegardless() }
        if needsPassword && NSApp.modalWindow == nil {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        if done && dismissal == nil {
            dismissal = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 1_200_000_000) }
                catch { return }
                self?.hide()
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }

    private func hide() {
        dismissal?.cancel()
        dismissal = nil
        session.dismiss(model.rows)
        panel?.orderOut(nil)
        model.rows = []
        onHide?()
    }
}

@MainActor
private final class ProgressRows: ObservableObject {
    @Published var rows: [ArchiveTask] = []
    static let rowHeight: CGFloat = 104
    var height: CGFloat { CGFloat(min(3, rows.count)) * Self.rowHeight }
}

private struct ArchiveProgressList: View {
    @ObservedObject var model: ProgressRows
    let queue: ArchiveQueue
    @State private var passwordTask: ArchiveTask?

    private var locked: ArchiveTask? { model.rows.first { $0.phase == .password } }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(model.rows, id: \.attempt) { task in
                    FloatingTaskRow(task: task, queue: queue) { passwordTask = task }
                        .frame(height: ProgressRows.rowHeight)
                        .overlay(alignment: .bottom) {
                            if task.attempt != model.rows.last?.attempt { Divider().padding(.horizontal, 14) }
                        }
                }
            }
        }
        .onAppear { passwordTask = locked }
        .onChange(of: locked?.attempt) { _ in
            if passwordTask == nil { passwordTask = locked }
        }
        .sheet(item: $passwordTask) { task in
            ArchivePasswordView(queue: queue, task: task)
        }
    }
}

// 非激活面板里的系统进度条会变灰。保留 ProgressView 的辅助功能语义，
// 让确定进度始终按当前百分比填充，等待引擎回报时才使用系统动画。
private struct FloatingProgressStyle: ProgressViewStyle {
    let color: Color

    @ViewBuilder
    func makeBody(configuration: ProgressViewStyleConfiguration) -> some View {
        if let fraction = configuration.fractionCompleted {
            GeometryReader { bounds in
                Capsule().fill(Color.primary.opacity(0.1))
                    .overlay(alignment: .leading) {
                        Capsule().fill(color)
                            .frame(width: bounds.size.width * min(1, max(0, fraction)))
                    }
            }
            .frame(height: 6)
        } else {
            ProgressView().progressViewStyle(.linear)
        }
    }
}

private struct FloatingTaskRow: View {
    let task: ArchiveTask
    let queue: ArchiveQueue
    let unlock: () -> Void
    @State private var confirming = false

    private var progress: Double {
        if task.phase == .finished { return 1 }
        if task.phase == .cancelled { return max(0, task.displayedProgress) }
        return task.displayedProgress
    }

    private var status: String {
        switch task.phase {
        case .waiting: return "排队中"
        case .running: return task.copyFraction != nil ? "正在复制" : task.extracting ? "正在解压" : "正在压缩"
        case .paused: return "已暂停"
        case .cancelling: return "正在取消"
        case .cancelled: return "已取消"
        case .password: return "等待密码"
        case .failed: return "处理失败"
        case .finished: return task.extracting ? "解压完成" : "压缩完成"
        }
    }

    private var appearance: (symbol: String, color: Color) {
        switch task.phase {
        case .finished: return ("checkmark.circle.fill", .green)
        case .failed: return ("exclamationmark.triangle.fill", .red)
        case .password: return ("lock.fill", .orange)
        case .paused: return ("pause.circle.fill", .orange)
        case .cancelled, .cancelling: return ("xmark.circle", .secondary)
        default: return (task.extracting ? "arrow.down.doc.fill" : "archivebox.fill", .accentColor)
        }
    }

    var body: some View {
        let style = appearance
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: style.symbol).font(.title2)
                    .foregroundStyle(style.color).frame(width: 34, height: 34)
                    .background(style.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title).font(.headline).lineLimit(1).truncationMode(.middle).help(task.title)
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                controls
            }
            if task.phase == .failed {
                Text(task.error).font(.callout).foregroundStyle(.red).lineLimit(2)
                    .help(task.error).textSelection(.enabled)
            } else {
                ProgressView(value: progress < 0 ? nil : progress)
                    .progressViewStyle(FloatingProgressStyle(color: style.color))
                    .accessibilityLabel(task.title + "进度")
                HStack {
                    Text(detail).lineLimit(1).truncationMode(.middle).help(detail)
                    Spacer()
                    if progress >= 0 {
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                            .fontWeight(.semibold)
                    }
                }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .alert("取消此任务？", isPresented: $confirming) {
            Button("返回", role: .cancel) {}
            Button("取消任务", role: .destructive) {
                queue.cancelAll(attempts: [task.attempt])
            }
        } message: {
            Text("将停止处理“\(task.title)”并清理临时文件，原文件会保留。")
        }
    }

    private var detail: String {
        if task.phase == .finished { return task.results.first?.path ?? task.stats }
        if !task.error.isEmpty { return task.error }
        if !task.spaceWarning.isEmpty { return task.spaceWarning }
        return task.stats.isEmpty ? task.detail : task.stats
    }

    @ViewBuilder
    private var controls: some View {
        if task.canPause {
            control("暂停", symbol: "pause.fill") { queue.pause(task.id) }.disabled(queue.upgrading)
        } else if task.phase == .paused {
            control("继续", symbol: "play.fill") { queue.resume(task.id) }
        } else if task.phase == .password {
            Button("输入密码…", action: unlock)
        } else if task.phase == .failed {
            Button("重试") { queue.retry(task.id) }.disabled(queue.upgrading)
        } else if task.phase == .finished, !task.results.isEmpty {
            control("在访达中显示", symbol: "magnifyingglass") { queue.reveal(task.id) }
        }
        if task.canCancel {
            control("取消任务", symbol: "xmark") { confirming = true }
        }
    }

    private func control(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.callout.weight(.semibold))
                .frame(width: 25, height: 25).background(.quaternary, in: Circle())
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title)
    }
}
