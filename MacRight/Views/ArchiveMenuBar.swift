import SwiftUI
import Combine

// 宿主运行时始终显示菜单栏入口。Scene 本身不订阅队列，避免每次进度更新刷新整个应用。
@MainActor
struct ArchiveMenuBar: Scene {
    nonisolated static let preferenceKey = "archiveShowMenuBar"
    let openSettings: () -> Void
    let queue: ArchiveQueue

    var body: some Scene {
        MenuBarExtra {
            ArchiveMenuPanel(queue: queue, openSettings: openSettings)
        } label: {
            ArchiveMenuLabel(queue: queue)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private struct ArchiveMenuLabel: View {
    let queue: ArchiveQueue
    @AppStorage(ArchiveMenuBar.preferenceKey) private var showProgressText = false
    @State private var status = ArchiveMenuState()

    private func refresh() {
        let next = ArchiveMenuState(queue.tasks)
        if next != status { status = next }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: status.symbol)
            if showProgressText && !status.text.isEmpty { Text(status.text).monospacedDigit() }
        }
        .accessibilityLabel("MacRight+，" + status.description)
        .help("MacRight+ · " + status.description)
        .onAppear(perform: refresh)
        // 限制图标刷新频率，不在节流器中保留整个任务数组。
        .onReceive(queue.objectWillChange.throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true)) {
            refresh()
        }
    }
}

@MainActor
private struct ArchiveMenuPanel: View {
    @ObservedObject var queue: ArchiveQueue
    let openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let active = queue.tasks.filter { !$0.phase.terminal }
        let running = active.filter { $0.phase == .running }
        let waiting = active.filter { $0.phase == .password }.count
        let paused = active.filter { $0.phase == .paused }.count
        let queued = active.filter { $0.phase == .waiting }.count
        let cancelling = active.filter { $0.phase == .cancelling }.count
        let failures = queue.tasks.filter { $0.phase == .failed }.count
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("MacRight+", systemImage: "archivebox").font(.headline)
                Spacer()
                Button("打开任务中心") {
                    dismiss()
                    queue.taskCenterRequests.send()
                }
            }
            Divider()
            if queue.upgrading {
                Label("任务结束后将退出并升级", systemImage: "clock")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if active.isEmpty {
                Text("没有进行中的任务").foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("\(running.count) 项运行中").fontWeight(.medium)
                    Spacer()
                    Text("共 \(active.count) 项未完成").foregroundStyle(.secondary)
                }
                ForEach(running) { task in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(task.title).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            if task.copyFraction != nil { Text("复制中").foregroundStyle(.secondary) }
                            if task.displayedProgress >= 0 {
                                Text(task.displayedProgress, format: .percent.precision(.fractionLength(0)))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                        ProgressView(value: task.displayedProgress < 0 ? nil : task.displayedProgress)
                            .progressViewStyle(.linear)
                    }
                }
                if waiting > 0 {
                    Label("\(waiting) 项等待密码，请在任务中心输入", systemImage: "lock.fill")
                        .foregroundStyle(.orange)
                }
                if paused > 0 {
                    Label("\(paused) 项已暂停", systemImage: "pause.circle").foregroundStyle(.secondary)
                }
                if queued > 0 {
                    Label("\(queued) 项排队中", systemImage: "clock").foregroundStyle(.secondary)
                }
                if cancelling > 0 {
                    Label("\(cancelling) 项正在取消", systemImage: "xmark.circle").foregroundStyle(.secondary)
                }
            }
            if failures > 0 {
                Label("\(failures) 项失败", systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            ArchiveBulkControls(queue: queue)
            Divider()
            HStack {
                Button("打开设置…") {
                    dismiss()
                    openSettings()
                }
                Spacer()
                Button("退出 MacRight+") {
                    dismiss()
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(16)
        .frame(width: 362)
    }
}
