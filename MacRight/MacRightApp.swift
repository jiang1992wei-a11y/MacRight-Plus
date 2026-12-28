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
    }
}

@MainActor
private final class ArchiveAppDelegate: NSObject, NSApplicationDelegate {
    let archive = ArchiveModel()

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let queue = archive.queue
        guard queue.activeCount > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "还有 \(queue.activeCount) 项任务未完成"
        alert.informativeText = "关闭窗口后任务仍会继续。退出会取消所有未完成的任务，包括暂停和等待密码的任务。"
        alert.addButton(withTitle: "继续任务")
        alert.addButton(withTitle: "取消任务并退出")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        guard queue.activeCount > 0 else { return .terminateNow }
        queue.cancelAll { sender.reply(toApplicationShouldTerminate: true) }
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
