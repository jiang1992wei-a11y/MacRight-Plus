import SwiftUI

@main
struct MacRightApp: App {
    @NSApplicationDelegateAdaptor(ArchiveAppDelegate.self) private var delegate

    var body: some Scene {
        Window("MacRight+", id: "main") {
            ContentView(archive: delegate.archive)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1140, height: 730)
        .windowToolbarStyle(.unifiedCompact)
        .commands { SettingsShortcut() }
        ArchiveMenuBar(queue: delegate.archive.queue)
    }
}

@MainActor
private final class ArchiveAppDelegate: NSObject, NSApplicationDelegate {
    let archive = ArchiveModel()
    private var waiting: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task.detached(priority: .background) {
            _ = ArchiveScratch.shared.interrupted(cleanPrivate: true)
        }
    }

    private struct Installation {
        let request: URL
        let reply: URL
        let token: String

        init?() {
            guard let root = Preferences.shared.root?.appendingPathComponent("Install", isDirectory: true) else { return nil }
            request = root.appendingPathComponent("\(getpid()).request")
            guard let text = try? String(contentsOf: request, encoding: .utf8),
                  UUID(uuidString: text)?.uuidString == text else { return nil }
            token = text
            reply = root.appendingPathComponent(text + ".reply")
            if !valid { return nil }
        }

        var valid: Bool {
            guard let values = try? request.resourceValues(forKeys: [.contentModificationDateKey]),
                  let date = values.contentModificationDate, abs(date.timeIntervalSinceNow) < 10 else { return false }
            return (try? String(contentsOf: request, encoding: .utf8)) == token
        }

        func signal(_ status: String) {
            if valid { try? Data(status.utf8).write(to: reply, options: .atomic) }
        }
    }

    // 等待期间允许恢复暂停任务、输入口令或取消升级。安装脚本离开后撤销等待，不自动退出。
    private func waitForJobs(_ install: Installation) {
        let queue = archive.queue
        queue.setUpgrading(true)
        install.signal("wait")
        waiting = Task { @MainActor [weak self] in
            defer { self?.waiting = nil }
            while queue.upgrading && install.valid {
                if queue.activeCount == 0 && ArchiveDragTransfers.shared.activeCount == 0 {
                    install.signal("exiting")
                    NSApp.terminate(nil)
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            queue.setUpgrading(false)
            install.signal("cancel")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let queue = archive.queue
        let transfers = ArchiveDragTransfers.shared
        let count = queue.activeCount + transfers.activeCount
        guard count > 0 else { return .terminateNow }
        let install = Installation()
        if queue.upgrading { return .terminateCancel }
        let alert = NSAlert()
        alert.messageText = "还有 \(count) 项任务未完成"
        if install != nil {
            alert.informativeText = "安装或回滚需要退出应用。选择等待后，请在任务中心继续暂停的任务或输入密码。"
            alert.addButton(withTitle: "取消升级")
            alert.addButton(withTitle: "任务完成后升级")
            alert.addButton(withTitle: "取消任务并升级").hasDestructiveAction = true
        } else {
            alert.informativeText = "关闭窗口后任务仍会继续。退出会取消所有未完成的任务，包括暂停和等待密码的任务。"
            alert.addButton(withTitle: "继续任务")
            alert.addButton(withTitle: "取消任务并退出")
        }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if let install {
            guard install.valid else { return .terminateCancel }
            if response == .alertSecondButtonReturn {
                waitForJobs(install)
                return .terminateCancel
            }
            guard response == .alertThirdButtonReturn else { install.signal("cancel"); return .terminateCancel }
            install.signal("wait")
        } else if response != .alertSecondButtonReturn { return .terminateCancel }
        guard queue.activeCount + transfers.activeCount > 0 else { return .terminateNow }
        queue.setUpgrading(true)
        let group = DispatchGroup()
        group.enter()
        transfers.cancelAll { group.leave() }
        group.enter()
        queue.cancelAll { group.leave() }
        group.notify(queue: .main) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

private struct SettingsShortcut: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { openWindow(id: "main") }
                .keyboardShortcut(",")
        }
    }
}
