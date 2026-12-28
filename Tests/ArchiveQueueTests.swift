import Foundation

// 使用真实 7zz 测试调度和密码重试。结果定位由闭包接收，测试不打开访达或写入用户配置。
@main
@MainActor
struct ArchiveQueueTests {
    static func waitFor(_ label: String, until ready: () -> Bool) async throws {
        let end = Date().addingTimeInterval(30)
        while !ready() {
            if Date() > end { throw SettingsError("等待超时：\(label)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    static func main() async throws {
        let tool = URL(fileURLWithPath: CommandLine.arguments[1])
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("队列 \(UUID())", isDirectory: true)
        let dest = root.appendingPathComponent("输出", isDirectory: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        var revealed: [[URL]] = []
        let queue = ArchiveQueue(executable: tool) { revealed.append($0) }
        let model = ArchiveModel(queue: queue)
        var prefs = ArchivePreferences()
        prefs.limit = 1
        prefs.format = "7Z"
        prefs.level = 1
        model.configure(prefs)
        model.reset()
        precondition(model.format == .seven && model.level == .fast && queue.limit == 1)
        let originals = ["报告.txt", "报告.md", "附件.dat"].map { root.appendingPathComponent($0) }
        for file in originals { try Data(file.lastPathComponent.utf8).write(to: file) }
        model.setInputs(originals)
        model.setDestination(dest)
        let merged = try model.makeJobs(in: dest)
        precondition(merged.count == 1 && merged[0].inputs == originals && merged[0].clean)
        model.separate = true
        let separate = try model.makeJobs(in: dest)
        precondition(separate.map(\.name) == ["报告.txt", "报告.md", "附件"])
        model.start()
        precondition(queue.tasks.map(\.phase) == [.running, .waiting, .waiting])
        let first = queue.tasks[0].id
        queue.pause(first)
        precondition(queue.tasks[0].phase == .paused)
        queue.cancel(queue.tasks[2].id)
        precondition(queue.tasks[2].phase == .cancelled)
        queue.resume(first)
        try await waitFor("顺序完成") { queue.activeCount == 0 }
        precondition(queue.tasks.map(\.phase) == [.finished, .finished, .cancelled])
        precondition(revealed.count == 1 && revealed[0].count == 2)
        queue.retry(queue.tasks[2].id)
        try await waitFor("取消后重试") { queue.activeCount == 0 }
        precondition(queue.tasks.allSatisfy { $0.phase == .finished })
        let unpack = queue.tasks.flatMap(\.results)
        queue.clearCompleted()
        precondition(queue.tasks.isEmpty && unpack.allSatisfy { fm.fileExists(atPath: $0.path) })
        print("PASS: default format and level, merge and separate, queue limit, pause, resume, cancellation and retry")

        prefs.limit = 2
        prefs.selectResults = false
        model.configure(prefs)
        let previous = revealed.count
        model.setExtracting(true)
        model.setInputs(unpack)
        model.setDestination(dest)
        let jobs = try model.makeJobs(in: dest)
        precondition(jobs.count == 3 && jobs.allSatisfy { $0.smart })
        model.start()
        precondition(queue.tasks.map(\.phase) == [.running, .running, .waiting])
        try await waitFor("批量解压") { queue.activeCount == 0 }
        for (i, t) in queue.tasks.enumerated() {
            precondition(t.phase == .finished && t.results.count == 1)
            let data = try Data(contentsOf: t.results[0].appendingPathComponent(originals[i].lastPathComponent))
            precondition(data == Data(originals[i].lastPathComponent.utf8))
        }
        precondition(revealed.count == previous)
        queue.reveal(queue.tasks[0].id)
        precondition(revealed.last == queue.tasks[0].results)
        queue.clearCompleted()
        print("PASS: two active slots, batch extraction, preferences and explicit Finder reveal")

        func encrypted(_ n: Int, _ secret: String) throws -> URL {
            let configuration = ArchiveJob(inputs: [originals[0]], destination: dest, format: .seven,
                                           level: .fast, name: "加密\(n)", password: secret,
                                           hideNames: true, extracting: false, here: false)
            return try ArchiveEngine(executable: tool).run(configuration) { _ in }[0]
        }
        let protected = try [encrypted(1, "第一组"), encrypted(2, "第一组"), encrypted(3, "第三组")]
        model.setExtracting(true)
        model.setInputs(protected + [unpack[0]])
        model.setDestination(dest)
        model.start()
        try await waitFor("等待密码不阻塞后续任务") {
            queue.tasks.map(\.phase) == [.password, .password, .password, .finished]
        }
        queue.unlock(queue.tasks[0].id, password: "", reuse: true)
        precondition(!queue.tasks[0].error.isEmpty && queue.tasks[0].phase == .password)
        queue.unlock(queue.tasks[0].id, password: "第一组", reuse: true)
        try await waitFor("不同口令隔离") {
            queue.tasks.map(\.phase) == [.finished, .finished, .password, .finished]
        }
        precondition(!queue.tasks[2].error.isEmpty)
        queue.unlock(queue.tasks[2].id, password: "第三组", reuse: false)
        try await waitFor("正确口令") { queue.activeCount == 0 }
        precondition(queue.tasks.allSatisfy { $0.phase == .finished })
        queue.clearCompleted()
        print("PASS: batch password reuse, per-archive retry and unrelated tasks run while waiting for passwords")

        model.setInputs([originals[0]])
        model.setFormat(.seven)
        model.split = true
        model.splitMB = 1
        model.encrypted = true
        model.password = "分卷示例"
        model.confirmation = "分卷示例"
        let parts = try model.makeJobs(in: dest)
        precondition(parts[0].splitMB == 1 && parts[0].password != nil)
        model.setFormat(.gzip)
        precondition(!model.split && !model.encrypted && model.password.isEmpty && model.confirmation.isEmpty)
        model.setExtracting(true)
        model.setInputs([dest.appendingPathComponent("数据.zip.001"),dest.appendingPathComponent("备份.7z.001")])
        let volumes = try model.makeJobs(in: dest)
        precondition(volumes.map(\.name) == ["数据","备份"])
        try queue.enqueue(separate)
        queue.pause(queue.tasks[0].id)
        var exited = false
        queue.cancelAll { exited = true }
        try await waitFor("退出清理") { exited }
        let leftovers = try fm.contentsOfDirectory(atPath: dest.path).filter { $0.hasPrefix(".MacRight-") }
        precondition(queue.activeCount == 0 && leftovers.isEmpty)
        print("PASS: split names, switching formats clears passwords, shutdown cancels waiting and paused operations")
    }
}
