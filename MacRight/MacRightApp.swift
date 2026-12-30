import SwiftUI
import Combine

@main
struct MacRightApp: App {
    @NSApplicationDelegateAdaptor(ArchiveAppDelegate.self) private var delegate

    var body: some Scene {
        // 不声明自动创建的主窗口。由应用委托按启动原因决定是否显示设置。
        ArchiveMenuBar(openSettings: { delegate.showMain(.general) }, queue: delegate.archive.queue)
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("设置…") { delegate.showMain() }.keyboardShortcut(",")
                }
            }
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
    private var pendingMain: Task<Void, Never>?
    private var progress: ArchiveProgressPanel?
    private var temporaryRun = false
    private var idleExit: Task<Void, Never>?
    private var queueActivity: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        progress = ArchiveProgressPanel(queue: archive.queue)
        progress?.onHide = { [weak self] in self?.scheduleIdleExit() }
        queueActivity = archive.queue.$activeCount.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.scheduleIdleExit()
        }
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
            requestMain()
        } else {
            scheduleOpen()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !opening && sender.modalWindow == nil { requestMain() }
        return false
    }

    // AppKit 可能先把已有窗口提到前面，再投递被挂起的打开文件事件。
    // 直接点击窗口时保留焦点，其他激活先撤下窗口，等系统区分打开应用和打开文件。
    func applicationWillBecomeActive(_ notification: Notification) {
        guard NSApp.activationPolicy() == .regular, let window, !window.isKeyWindow, !opening,
              NSApp.modalWindow == nil, progress?.isVisible != true,
              NSApp.currentEvent?.windowNumber != window.windowNumber,
              NSEvent.pressedMouseButtons == 0, hideMain() else { return }
        requestMain()
    }

    @discardableResult
    private func hideMain() -> Bool {
        guard let window, window.isVisible, !window.isMiniaturized,
              window.attachedSheet == nil, !window.styleMask.contains(.fullScreen) else { return false }
        let animation = window.animationBehavior
        window.animationBehavior = .none
        window.orderOut(nil)
        window.animationBehavior = animation
        return true
    }

    // 仅推迟隐式的主窗口请求。解压、右键交接、主动打开设置及密码提示都无需等待。
    private func requestMain() {
        pendingMain?.cancel()
        pendingMain = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 200_000_000) }
            catch { return }
            guard let self, !self.opening, self.pending.isEmpty, NSApp.modalWindow == nil else { return }
            self.showMain()
        }
    }

    func showMain(_ page: Page? = nil) {
        temporaryRun = false
        idleExit?.cancel()
        pendingMain?.cancel()
        pendingMain = nil
        // Info.plist 默认以 accessory 启动。仅在确实需要完整窗口时加入程序坞。
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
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
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === window else { return }
        pendingMain?.cancel()
        navigation.dropReader.cancel()
        archive.clearPasswords()
        window = nil
        NSApp.setActivationPolicy(.accessory)
    }

    // 同一打开事件中的文件作为一批处理，保留不同打开事件各自的目录授权。
    func application(_ application: NSApplication, open urls: [URL]) {
        // 同一选择器还在等待确认时，再次打开同一批文件不应弹出第二个面板。
        guard !urls.isEmpty, !pending.contains(urls) else { return }
        idleExit?.cancel()
        pendingMain?.cancel()
        pendingMain = nil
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
            scheduleIdleExit()
        }
        while let urls = pending.first {
            do { try openDocuments(urls) }
            catch { showError(error.localizedDescription) }
            // runModal 的嵌套事件循环会收到新的打开请求，处理结束后才释放当前批次。
            pending.removeFirst()
        }
    }

    private func openDocuments(_ files: [URL]) throws {
        // 仅由文件交接启动的会话自动退出，不能丢弃用户打开的编辑窗口。
        if window == nil { temporaryRun = true }
        let input = try ArchiveInput(files)
        let direct = input.runsInBackground
        if direct {
            hideMain()
            if window?.isVisible != true && NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
            }
        } else { navigation.dropReader.cancel() }
        let model = direct ? ArchiveModel(queue: archive.queue) : archive
        model.configure(try Preferences.shared.menuConfiguration().archive)
        let prior = model.submitted
        model.receive(input)
        if direct {
            if let message = model.notice { showError(message) }
            else if !model.error.isEmpty { showError(model.error) }
        } else {
            let form: Page = model.mode.image ? .images : .archives
            showMain(prior != model.submitted ? .tasks : form)
        }
    }

    private var canExitWhenIdle: Bool {
        temporaryRun && window == nil && pending.isEmpty && !opening && !needsTasks &&
        archive.queue.activeCount == 0 && !archive.queue.upgrading && waiting == nil &&
        progress?.isVisible != true
    }

    private func scheduleIdleExit() {
        idleExit?.cancel()
        guard canExitWhenIdle else { return }
        // 等待浮窗更新、系统选择器关闭和紧接着到达的打开请求。
        idleExit = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 350_000_000) }
                catch { return }
                guard let self, self.canExitWhenIdle else { return }
                if self.pendingMain != nil || NSApp.modalWindow != nil ||
                    ArchiveDragTransfers.shared.activeCount > 0 { continue }
                NSApp.terminate(nil)
                return
            }
        }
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
