import AppKit
import Darwin

// 用 Launch Services 正常请求退出。等待期间不解绑 Finder，不移动应用，也不发送强制退出信号。
func prepare() throws {
    guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileReadInvalidFileName) }
    let target = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.macright.app")
        .filter { $0.bundleURL?.standardizedFileURL.path == target.path && !$0.isTerminated }
    let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MacRight/Install", isDirectory: true)
    for app in running {
        let pid = app.processIdentifier
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let request = root.appendingPathComponent("\(pid).request")
        let token = UUID().uuidString
        let reply = root.appendingPathComponent(token + ".reply")
        try Data(token.utf8).write(to: request, options: .atomic)
        defer {
            try? FileManager.default.removeItem(at: request)
            try? FileManager.default.removeItem(at: reply)
        }
        print("==> 正在请求 MacRight+ 正常退出，如有未完成任务，请在应用中选择。")
        guard app.terminate() || app.isTerminated else { throw CocoaError(.userCancelled) }
        var deadline = ProcessInfo.processInfo.systemUptime + 120
        var waiting = false
        while !app.isTerminated && kill(pid, 0) == 0 {
            let state = try? String(contentsOf: reply, encoding: .utf8)
            if state == "cancel" { throw CocoaError(.userCancelled) }
            if state == "wait" {
                if !waiting { print("==> 等待已有任务结束，可在任务中心取消升级。") }
                waiting = true
                deadline = ProcessInfo.processInfo.systemUptime + 120
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CocoaError(.userCancelled) }
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: request.path)
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
    }
}

do { try prepare() }
catch {
    fputs("未完成正常退出，已停止安装。请在任务结束后重试。\n", stderr)
    exit(1)
}
