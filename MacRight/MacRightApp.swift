import SwiftUI
import Combine

@main
struct MacRightApp: App {
    @NSApplicationDelegateAdaptor(ArchiveAppDelegate.self) private var delegate

    var body: some Scene {
        // 不声明自动创建的主窗口。由应用委托按启动原因决定是否显示设置。
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("设置…") { delegate.showMain() }.keyboardShortcut(",")
                }
            }
        ArchiveMenuBar(queue: delegate.archive.queue)
    }
}

@MainActor
private final class MainNavigation: ObservableObject {
    @Published var page = Page.menu
    let dropReader = ArchiveDropReader()
}

private struct MainContent: View {
    let archive: ArchiveModel
    @ObservedObject var navigation: MainNavigation

    var body: some View {
        ContentView(archive: archive, dropReader: navigation.dropReader, page: $navigation.page)
    }
}

@MainActor
private final class ArchiveAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let archive = ArchiveModel()
    private let navigation = MainNavigation()
    private var window: NSWindow?
    private var waiting: Task<Void, Never>?
    private var taskRequests: AnyCancellable?
    private var launched = false
    private var opening = false
    private var pending = [[URL]]()
    private var needsTasks = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task.detached(priority: .background) {
            _ = ArchiveScratch.shared.interrupted(cleanPrivate: true)
        }
        taskRequests = archive.queue.taskCenterRequests.sink { [weak self] in
            guard let self else { return }
            if self.opening { self.needsTasks = true }
            else { self.showMain(.tasks) }
        }
        launched = true
        // AppKit 可能等应用激活后才投递打开文件事件，不能仅凭队列为空判断普通启动。
        let normalLaunch = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true
        if pending.isEmpty && normalLaunch {
            showMain()
        } else {
            scheduleOpen()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !opening && sender.modalWindow == nil { showMain() }
        return false
    }

    func showMain(_ page: Page? = nil) {
        if let page { navigation.page = page }
        else if window == nil { navigation.page = archive.queue.activeCount > 0 ? .tasks : .menu }
        if window == nil {
            let root = MainContent(archive: archive, navigation: navigation)
            let host = NSHostingController(rootView: root)
            host.sizingOptions = [.minSize]
            let main = NSWindow(contentViewController: host)
            main.title = "MacRight+"
            main.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            main.isReleasedWhenClosed = false
            main.isRestorable = false
            main.delegate = self
            main.setContentSize(NSSize(width: 1140, height: 730))
            main.center()
            main.setFrameAutosaveName("MacRightMain")
            window = main
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === window else { return }
        navigation.dropReader.cancel()
        archive.clearPasswords()
        window = nil
    }

    // 同一打开事件中的文件作为一批处理，保留不同打开事件各自的目录授权。
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        pending.append(urls)
        scheduleOpen()
    }

    private func scheduleOpen() {
        guard launched, !pending.isEmpty, !opening else { return }
        opening = true
        // 先返回系统的启动或打开回调，再进入选择目录的模态事件循环。
        DispatchQueue.main.async { self.drain() }
    }

    private func drain() {
        defer {
            opening = false
            if needsTasks { needsTasks = false; showMain(.tasks) }
        }
        while !pending.isEmpty {
            let urls = pending.removeFirst()
            if urls.count == 1, let link = urls.first, link.scheme == ArchiveRequest.scheme {
                navigation.dropReader.cancel()
                let prior = archive.submitted
                archive.receive(link)
                let form: Page = archive.mode.image ? .images : .archives
                showMain(prior != archive.submitted ? .tasks : form)
            } else {
                openDocuments(urls)
            }
        }
    }

    private func openDocuments(_ files: [URL]) {
        let mode = UserDefaults.standard.string(forKey: ArchiveOpenMode.preferenceKey)
            .flatMap(ArchiveOpenMode.init(rawValue:)) ?? .folder
        do {
            let prefs = try Preferences.shared.menuConfiguration().archive
            if mode.usesMainWindow(for: files) {
                navigation.dropReader.cancel()
                archive.configure(prefs)
                archive.openFiles(files, mode: mode)
                showMain(archive.mode.image ? .images : .archives)
                return
            }

            // 临时表单共享应用级队列，不改变窗口里正在编辑的任务。
            let direct = ArchiveModel(queue: archive.queue)
            direct.configure(prefs)
            // 访达唤醒已运行的程序时，避免设置页被一起带到选择面板下面。
            // 仅暂时移走原有普通窗口，保留最小化、全屏和正在编辑的表单。
            let existing = window.flatMap { candidate in
                candidate.isVisible && !candidate.isMiniaturized && candidate.attachedSheet == nil &&
                    !candidate.styleMask.contains(.fullScreen) ? candidate : nil
            }
            existing?.orderOut(nil)
            defer { existing?.orderBack(nil) }
            NSApp.activate(ignoringOtherApps: true)
            direct.openFiles(files, mode: mode)
            if let message = direct.notice { showError(message) }
            else if !direct.error.isEmpty { showError(direct.error) }
        } catch { showError(error.localizedDescription) }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "压缩与解压"
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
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
