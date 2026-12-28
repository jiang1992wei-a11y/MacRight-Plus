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
        guard archive.busy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "当前任务尚未完成"
        alert.informativeText = "可以关闭窗口让任务继续，也可以取消任务并退出。"
        alert.addButton(withTitle: "继续任务")
        alert.addButton(withTitle: "取消任务并退出")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        guard archive.busy else { return .terminateNow }
        archive.quitWhenStopped = true
        archive.cancel()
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
