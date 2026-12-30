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

    static func testCatalog() {
        var catalog = ArchiveCatalog([
            ArchiveMember(path: "资料/子目录/报告.txt", isDirectory: false, size: 8),
            ArchiveMember(path: "资料/空", isDirectory: true, size: 0),
            ArchiveMember(path: "资料", isDirectory: true, size: 0),
            ArchiveMember(path: "资料.txt", isDirectory: false, size: 1),
            ArchiveMember(path: "资料/子目录", isDirectory: true, size: 0),
            ArchiveMember(path: "资料/子目录/附件.dat", isDirectory: false, size: 2)
        ])
        func index(_ path: String) -> Int { catalog.items.firstIndex { $0.path == path }! }
        func visible() -> Set<String> { Set(catalog.visible.map { catalog.items[$0].path }) }
        precondition(catalog.currentIsRoot && visible() == ["资料", "资料.txt"])
        precondition(catalog.count == 4 && catalog.all && catalog.selection == nil)
        catalog.query = "资料"
        catalog.enter(index("资料"))
        precondition(!catalog.currentIsRoot && catalog.query.isEmpty && visible() == ["资料/空", "资料/子目录"])
        catalog.toggleAll()
        precondition(!catalog.hasSelection && catalog.selection == [])
        catalog.query = "  报告  "
        precondition(visible() == ["资料/子目录/报告.txt"])
        catalog.toggle(catalog.visible[0])
        precondition(catalog.selection == ["资料/子目录/报告.txt"])
        let parent = index("资料"), child = index("资料/子目录")
        precondition(catalog.mark(parent) == .partial && catalog.mark(child) == .partial)
        catalog.enter(child)
        precondition(catalog.query.isEmpty && visible() == ["资料/子目录/报告.txt", "资料/子目录/附件.dat"])
        precondition(catalog.selection == ["资料/子目录/报告.txt"])
        catalog.toggle(child)
        precondition(catalog.selected == 2 && catalog.selection == ["资料/子目录"])
        catalog.toggle(index("资料/空"))
        precondition(catalog.selected == 3 && catalog.selection == ["资料"])
        precondition(catalog.mark(parent) == .all && catalog.mark(index("资料.txt")) == .none)
        catalog.toggle(parent)
        precondition(!catalog.hasSelection)
        catalog.toggleAll()
        precondition(catalog.all && catalog.selection == nil)
        print("PASS: catalog hierarchy, search, recursive selection, empty folders and partial marks")
    }

    static func testArchiveModes(tool: URL, files: [URL], dest: URL) async throws {
        let fm = FileManager.default
        var revealed: [[URL]] = []
        let queue = ArchiveQueue(executable: tool) { revealed.append($0) }
        let model = ArchiveModel(queue: queue)
        let sourcePassword = "旧包密码"
        let targetPassword = "new-output-150"
        let package = ArchiveJob(inputs: files, destination: dest, format: .seven, level: .fast,
                                 name: "预览", password: sourcePassword, hideNames: true, extracting: false, here: false)
        let source = try ArchiveEngine(executable: tool).run(package) { _ in }[0]
        let browser = ArchiveBrowser(executable: tool)
        var loaded = 0
        browser.open(source) { loaded += 1 }
        try await waitFor("隐藏文件名的预览") { !browser.busy }
        precondition(browser.locked == .list && browser.catalog == nil && loaded == 0)
        browser.password = sourcePassword
        browser.run(.list) { loaded += 1 }
        try await waitFor("解锁目录") { !browser.busy }
        precondition(loaded == 1 && browser.catalog?.count == files.count)

        model.setMode(.preview)
        model.setInputs([source])
        model.setDestination(dest)
        model.browser.catalog = browser.catalog
        model.browser.password = browser.password
        browser.clear()
        precondition(browser.password.isEmpty && browser.catalog == nil)
        model.browser.catalog?.toggleAll()
        await model.start()
        precondition(!model.error.isEmpty && queue.tasks.isEmpty)
        let selected = files[1].lastPathComponent
        let index = model.browser.catalog!.items.firstIndex { $0.path == selected }!
        model.browser.catalog?.toggle(index)
        let extraction = try model.makeJobs(in: dest)
        precondition(extraction.count == 1 && extraction[0].selectedPaths == [selected])
        precondition(extraction[0].extracting && extraction[0].password == sourcePassword)
        await model.start()
        precondition(model.browser.catalog == nil && model.browser.password.isEmpty)
        try await waitFor("选择性提取") { queue.activeCount == 0 }
        precondition(queue.tasks.count == 1 && queue.tasks[0].phase == .finished)
        let contents = try fm.contentsOfDirectory(atPath: queue.tasks[0].results[0].path)
        precondition(contents == [selected])
        queue.clearCompleted()
        print("PASS: locked preview, ready callback, empty selection rejected and only checked file extracted")

        model.setMode(.convert)
        model.setInputs([source])
        model.setDestination(dest)
        precondition(model.format == .zip && model.name == "预览")
        model.sourcePassword = "错误的旧密码"
        model.encrypted = true
        model.password = targetPassword
        model.confirmation = targetPassword
        let conversion = try model.makeJobs(in: dest)
        precondition(conversion.count == 1 && conversion[0].converting && !conversion[0].extracting)
        precondition(conversion[0].sourcePassword == model.sourcePassword && conversion[0].password == targetPassword)
        await model.start()
        precondition(model.sourcePassword.isEmpty && model.password.isEmpty && model.confirmation.isEmpty)
        try await waitFor("源密码输入错误") { queue.tasks.first?.phase == .password }
        let task = queue.tasks[0]
        precondition(task.converting && task.encrypted && task.sourceUnlock && !task.error.isEmpty)
        queue.unlock(task.id, password: sourcePassword, reuse: false)
        try await waitFor("使用原密码解包、新密码重打包") { queue.activeCount == 0 }
        precondition(queue.tasks[0].phase == .finished && queue.tasks[0].results.count == 1)
        let converted = queue.tasks[0].results[0]
        precondition(converted.pathExtension == "zip" && fm.fileExists(atPath: source.path))
        let entries = try ArchiveEngine(executable: tool).list(converted, password: nil)
        precondition(Set(entries.map(\.path)) == Set(files.map(\.lastPathComponent)) && entries.allSatisfy(\.encrypted))
        queue.clearCompleted()

        let before = try fm.contentsOfDirectory(atPath: dest.path).sorted()
        let reveals = revealed.count
        model.setMode(.preview)
        model.setInputs([converted])
        model.browser.password = sourcePassword
        model.testArchive()
        try await waitFor("旧密码不能打开转换结果") { queue.tasks.first?.phase == .password }
        let test = queue.tasks[0]
        precondition(test.testing && !test.sourceUnlock && !test.error.isEmpty)
        queue.unlock(test.id, password: targetPassword, reuse: false)
        try await waitFor("完整性测试") { queue.activeCount == 0 }
        precondition(queue.tasks[0].phase == .finished && queue.tasks[0].results.isEmpty)
        queue.reveal(test.id)
        let after = try fm.contentsOfDirectory(atPath: dest.path).sorted()
        precondition(before == after && revealed.count == reveals)
        print("PASS: conversion password retry keeps target password, integrity test creates no output or reveal")

        model.setMode(.makeImage)
        model.setInputs(files)
        model.encrypted = true
        model.password = sourcePassword
        model.confirmation = sourcePassword
        let image = try model.makeJobs(in: dest)
        precondition(image.count == 1 && image[0].image?.format == "DMG" && image[0].password == sourcePassword)
        model.imageFormat = "ISO"
        do {
            _ = try model.makeJobs(in: dest)
            preconditionFailure("ISO 不支持加密")
        } catch is SettingsError {}
        model.setMode(.browseImage)
        model.setInputs([dest.appendingPathComponent("映像.dmg")])
        model.here = true
        model.browser.catalog = ArchiveCatalog(entries, mountedRoot: dest)
        let mounted = try model.makeJobs(in: dest)
        precondition(mounted[0].mountedRoot == dest && mounted[0].extracting && !mounted[0].here)
        precondition(mounted[0].password == nil && mounted[0].image == nil)
        print("PASS: image job configuration, ISO encryption rejected, mounted extraction limited to a folder")
    }

    static func testOpenFiles(tool: URL, file: URL, dest: URL) async throws {
        let fm = FileManager.default
        var reveals = [[URL]]()
        let grants = ArchiveFolderGrants(defaults: nil)
        let queue = ArchiveQueue(executable: tool, grants: grants) { reveals.append($0) }
        var promptsForOpen = [URL]()
        let model = ArchiveModel(queue: queue, browser: ArchiveBrowser(executable: tool), grants: grants) { folder, source, _ in
            precondition(!source)
            promptsForOpen.append(folder)
            return (folder, false)
        }
        let first = dest.appendingPathComponent("原目录", isDirectory: true)
        let second = dest.appendingPathComponent("另一处", isDirectory: true)
        for url in [first, second] { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
        let job = ArchiveJob(inputs: [file], destination: first, format: .gzip, level: .fast,
                             name: "压缩.文档", hideNames: false, extracting: false, here: false)
        let archive = try ArchiveEngine(executable: tool).run(job) { _ in }[0]
        let other = second.appendingPathComponent("副本.TAR.GZ")
        try fm.copyItem(at: archive, to: other)
        var prefs = ArchivePreferences()
        prefs.here = true
        model.configure(prefs)
        model.password = "旧表单"
        model.setDestination(dest)
        await model.openFiles([archive, archive], mode: .ask)
        precondition(model.mode == .unpack && model.inputs == [archive] && model.here)
        precondition(model.name == "压缩.文档" && model.password.isEmpty && model.destination == nil)
        precondition(queue.tasks.isEmpty)
        await model.openFiles([archive], mode: .preview)
        try await waitFor("双击预览") { !model.browser.busy }
        precondition(model.mode == .preview && model.browser.catalog?.items.map(\.path) == [file.lastPathComponent])
        await model.openFiles([archive, other], mode: .preview)
        precondition(model.mode == .unpack && model.notice != nil && queue.tasks.isEmpty)
        let multiple = try model.makeJobs(in: dest)
        precondition(multiple.map(\.name) == ["压缩.文档", "副本"])
        precondition(promptsForOpen.isEmpty)
        precondition(ArchiveOpenMode.ask.usesMainWindow(for: [archive]))
        precondition(ArchiveOpenMode.preview.usesMainWindow(for: [archive]))
        precondition(!ArchiveOpenMode.folder.usesMainWindow(for: [archive, other]))
        precondition(!ArchiveOpenMode.here.usesMainWindow(for: [archive]))
        await model.openFiles([archive, other], mode: .folder)
        precondition(promptsForOpen.map(\.path) == [first.path, second.path])
        try await waitFor("跨目录批量解压") { queue.activeCount == 0 }
        precondition(queue.tasks.count == 2 && queue.tasks.allSatisfy { $0.phase == .finished })
        let outputs = Set(queue.tasks.flatMap(\.results).map(\.path))
        precondition(outputs == [first.appendingPathComponent("压缩.文档").path, second.appendingPathComponent("副本").path])
        precondition(reveals == [queue.tasks.flatMap(\.results)] && queue.tasks.allSatisfy { $0.batchCount == 2 })
        queue.clearCompleted()
        prefs.here = false
        prefs.location = "choose"
        model.configure(prefs)
        await model.openFiles([other], mode: .here)
        precondition(promptsForOpen.count == 2)
        try await waitFor("忽略自选位置，解压到原处") { queue.activeCount == 0 }
        let direct = second.appendingPathComponent(file.lastPathComponent)
        precondition(queue.tasks.first?.results.first?.path == direct.path)
        let contents = try Data(contentsOf: direct)
        precondition(contents == Data(file.lastPathComponent.utf8))
        queue.clearCompleted()
        print("PASS: document open modes, compound suffix, duplicate filtering and multi-directory extraction")

        let folder = first.appendingPathComponent("实际目录.zip", isDirectory: false)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let link = first.appendingPathComponent("软链接.zip")
        try fm.createSymbolicLink(at: link, withDestinationURL: archive)
        let unsafeURLs = [file, folder, link, URL(string: "https://example.invalid/remote.zip")!,
                          URL(string: "file://example.invalid/remote.zip")!,
                          URL(string: "macright-archive://request/file.zip")!,
                          URL(string: archive.absoluteString + "?output=/tmp")!]
        for url in unsafeURLs {
            await model.openFiles([archive, url], mode: .here)
            precondition(model.notice != nil && queue.tasks.isEmpty)
        }
        let form = ArchiveModel(queue: queue, browser: ArchiveBrowser(executable: nil))
        for suffix in ["gz", "gzip", "bz2", "bz", "xz"] {
            let stream = first.appendingPathComponent("单文件.\(suffix)")
            try Data().write(to: stream)
            await form.openFiles([stream], mode: .ask)
            precondition(form.mode == .unpack && form.name == "单文件")
            let jobs = try form.makeJobs(in: dest)
            precondition(jobs.first?.inputs == [stream])
        }
        for suffix in ["dmg", "iso"] {
            let image = first.appendingPathComponent("映像.\(suffix)")
            precondition(ArchiveOpenMode.folder.usesMainWindow(for: [image]))
            try Data().write(to: image)
            await form.openFiles([image], mode: .here)
            precondition(form.mode == .browseImage && form.inputs == [image] && queue.tasks.isEmpty)
            await form.openFiles([image, archive], mode: .folder)
            precondition(form.notice != nil && queue.tasks.isEmpty)
        }
        print("PASS: reject non-files, links, URL parameters and mixed images, support single streams and image routing")

        // 使用独立的内存存储，避免读写主程序已记住的目录。
        try grants.add(first)
        try grants.add(second)
        precondition(grants.paths == [second.path, first.path])
        grants.remove(first.path)
        precondition(grants.paths == [second.path] && grants.resolve(first) == nil)
        grants.clear()
        for invalid in [link, archive, URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Volumes")] {
            do {
                try grants.add(invalid)
                preconditionFailure("记住了无效目录")
            } catch is SettingsError {}
        }
        do {
            try grants.remember(first, for: second)
            preconditionFailure("禁止为不同目录保留授权")
        } catch is SettingsError {}
        precondition(grants.count == 0)
        try grants.remember(first, for: first)
        try grants.remember(first, for: first)
        precondition(grants.count == 1 && grants.resolve(first)?.url.standardizedFileURL.path == first.standardizedFileURL.path)
        precondition(grants.resolve(folder) == nil && grants.resolve(dest) == nil)
        let oldDirectory = grants.resolve(first)!
        precondition(oldDirectory.matches(first) && !oldDirectory.matches(folder) && !oldDirectory.matches(dest))
        try fm.moveItem(at: first, to: dest.appendingPathComponent("已更名"))
        try fm.createDirectory(at: first, withIntermediateDirectories: false)
        precondition(!oldDirectory.matches(first) && grants.resolve(first) == nil && grants.count == 0)
        try grants.remember(second, for: second)
        grants.clear()
        precondition(grants.count == 0 && grants.resolve(second) == nil)
        print("PASS: exact-directory bookmark grants, stale directory replacement and explicit clearing")

        var change: (() -> Void)?
        var prompts = 0
        let picker = ArchiveModel(queue: queue, grants: grants) { folder, source, remember in
            prompts += 1
            precondition(!source && !remember)
            change?()
            return (folder, false)
        }
        picker.configure(prefs)
        change = { [weak picker] in picker?.setInputs([archive]) }
        await picker.openFiles([other], mode: .folder)
        precondition(prompts == 1 && queue.tasks.isEmpty && picker.inputs == [archive])
        let declined = ArchiveModel(queue: queue, grants: grants) { _, _, _ in nil }
        declined.configure(prefs)
        await declined.openFiles([other], mode: .folder)
        precondition(queue.tasks.isEmpty && declined.inputs == [other])
        print("PASS: stale picker result and cancellation cannot submit jobs or remember a different folder")
    }

    static func testDirectOpen(tool: URL, secure: URL, plain: URL, dest: URL) async throws {
        let fm = FileManager.default
        let root = dest.appendingPathComponent("后台解压")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let zip = root.appendingPathComponent("直接打开." + plain.pathExtension)
        try fm.copyItem(at: plain, to: zip)
        let broken = root.appendingPathComponent("损坏.zip")
        try Data("damaged".utf8).write(to: broken)
        let grants = ArchiveFolderGrants(defaults: nil)
        let queue = ArchiveQueue(executable: tool, grants: grants) { _ in }
        var attention = 0
        let token = queue.taskCenterRequests.sink { attention += 1 }
        defer { token.cancel() }
        var prompts = 0
        var cancel = true
        func open(_ file: URL) async {
            let form = ArchiveModel(queue: queue, grants: grants) { folder, source, _ in
                precondition(!source)
                prompts += 1
                return cancel ? nil : (folder, false)
            }
            await form.openFiles([file], mode: .folder)
        }
        await open(zip)
        precondition(prompts == 1 && queue.tasks.isEmpty && attention == 0)
        cancel = false
        try grants.remember(root, for: root)
        await open(zip)
        try await waitFor("记住目录后仍先选择位置") { queue.activeCount == 0 }
        precondition(prompts == 2 && attention == 0 && queue.tasks.first?.phase == .finished)
        grants.clear()
        await open(broken)
        try await waitFor("后台解压错误可见") { queue.activeCount == 0 }
        precondition(prompts == 3 && attention == 0 && queue.tasks.first?.phase == .failed)
        precondition(queue.tasks.first?.showProgressPanel == true)
        await open(secure)
        try await waitFor("后台解压密码请求") { queue.tasks.first?.phase == .password }
        precondition(prompts == 4 && attention == 0 && queue.tasks.first?.showProgressPanel == true)
        queue.cancel(queue.tasks[0].id)
        try await waitFor("取消密码输入") { queue.activeCount == 0 }
        precondition(attention == 0)
        print("PASS: direct open picker, cancellation, remembered folder, background completion, password and failure routing")

        let store = Preferences(root: root.appendingPathComponent("交接"))
        for action in [ArchiveAction.extract, .here, .unpack, .preview, .test, .convert] {
            let (link, record) = try ArchiveRequest.stage(action: action, urls: [zip], store: store)
            let input = try ArchiveInput([link], store: store)
            precondition(input.runsInBackground == (action == .extract || action == .here))
            precondition(!fm.fileExists(atPath: record.path))
            precondition((try? ArchiveInput([link], store: store)) == nil)
            if action == .extract {
                let prior = queue.tasks.map(\.id)
                let cancelled = ArchiveModel(queue: queue, grants: grants) { directory, source, _ in
                    precondition(!source && directory.standardizedFileURL.path == root.standardizedFileURL.path)
                    prompts += 1
                    return nil
                }
                await cancelled.receive(input)
                precondition(prompts == 5 && queue.tasks.map(\.id) == prior && attention == 0)
            }
        }
        for mode in ArchiveOpenMode.allCases {
            let input = ArchiveInput.documents([zip], mode)
            precondition(input.runsInBackground == (mode == .folder || mode == .here))
            precondition(!ArchiveInput.documents([root.appendingPathComponent("测试.dmg")], mode).runsInBackground)
        }
        let (quick, _) = try ArchiveRequest.stage(action: .zip, urls: [plain], store: store)
        let input = try ArchiveInput([quick], store: store)
        precondition(input.runsInBackground)
        let background = ArchiveModel(queue: queue, grants: grants) { _, _, _ in (root, false) }
        var preferences = ArchivePreferences()
        preferences.location = "choose"
        background.configure(preferences)
        await background.receive(input)
        precondition(background.submittedToPanel && queue.tasks[0].showProgressPanel && !queue.tasks[0].extracting)
        try await waitFor("快速压缩后台完成") { queue.activeCount == 0 }
        precondition(attention == 0 && queue.tasks[0].phase == .finished)
        print("PASS: direct Finder extraction picker, single-use handoff, cancellation and explicit window routes")
    }

    static func testPanelSession() {
        var session = ArchivePanelSession()
        var a = ArchiveTask(id: UUID(), title: "甲.zip", detail: "", extracting: true,
                            encrypted: false, batchCount: 1, showProgressPanel: true)
        var b = ArchiveTask(id: UUID(), title: "乙.zip", detail: "", extracting: false,
                            encrypted: false, batchCount: 1, showProgressPanel: true)
        var other = b
        other.showProgressPanel = false
        precondition(session.rows([a, other]).map(\.id) == [a.id])
        a.phase = .running
        a.copyFraction = 0.25
        precondition(session.rows([a])[0].displayedProgress == 0.25)
        session.dismiss([a])
        a.phase = .paused
        precondition(session.rows([a]).isEmpty)
        a.phase = .password
        precondition(session.rows([a]).count == 1)
        a.phase = .finished
        precondition(session.rows([a, b]).map(\.id) == [b.id])
        b.phase = .cancelled
        let last = session.rows([a, b])
        precondition(last.count == 1 && last[0].phase == .cancelled)
        session.dismiss(last)
        precondition(session.rows([a, b]).isEmpty)
        b.attempt = UUID()
        b.phase = .running
        precondition(session.rows([b]).count == 1)
        session.dismiss([b])
        b.phase = .failed
        precondition(session.rows([b]).count == 1)
        session.dismiss([b])
        precondition(session.rows([b]).isEmpty)
        print("PASS: floating progress, concurrent jobs, close without cancelling, password, failure and retry isolation")
    }

    static func testBatchLifetime(tool: URL, secure: URL, plain: URL, dest: URL) async throws {
        let grants = ArchiveFolderGrants(defaults: nil)
        var shown = [[URL]]()
        let queue = ArchiveQueue(executable: tool, grants: grants) { shown.append($0) }
        var prefs = ArchivePreferences()
        prefs.limit = 1
        queue.configure(prefs)
        func extract(_ file: URL) -> ArchiveJob {
            ArchiveJob(inputs: [file], destination: dest, format: .zip, level: .normal,
                       name: "生命周期", hideNames: false, extracting: true, here: false)
        }
        var lease: ArchiveDirectoryAccess? = ArchiveDirectoryAccess(dest)
        let released = { [weak lease] in lease == nil }
        try queue.enqueue([extract(plain), extract(secure)], access: lease)
        lease = nil
        try await waitFor("同批次等待密码") { queue.tasks.map(\.phase) == [.finished, .password] }
        precondition(!released() && shown.isEmpty)
        let firstResults = queue.tasks[0].results
        queue.clearCompleted()
        precondition(queue.tasks.count == 1 && queue.activeCount == 1)
        let id = queue.tasks[0].id
        queue.setUpgrading(true)
        do {
            try queue.enqueue([extract(plain)])
            preconditionFailure("升级期间仍可提交新任务")
        } catch is SettingsError {}
        queue.unlock(id, password: "第一组", reuse: false)
        try await waitFor("升级等待期间完成批次") { queue.activeCount == 0 }
        precondition(released() && queue.tasks[0].phase == .finished)
        precondition(shown == [firstResults + queue.tasks[0].results])
        queue.setUpgrading(false)
        queue.clearCompleted()

        try queue.enqueue([extract(secure)])
        try await waitFor("取消等待密码的任务") { queue.tasks.first?.phase == .password }
        let waiting = queue.tasks[0].id
        queue.cancel(waiting)
        precondition(queue.activeCount == 0 && queue.tasks.first?.phase == .cancelled)
        try await waitFor("取消后清理快照") {
            let files = try? FileManager.default.contentsOfDirectory(atPath: dest.path)
            return files?.contains { $0.hasPrefix(".MacRight-") } == false
        }
        queue.setUpgrading(true)
        queue.retry(waiting)
        precondition(queue.tasks[0].phase == .cancelled)
        queue.setUpgrading(false)
        queue.retry(waiting)
        precondition(queue.tasks[0].phase == .password)
        queue.unlock(waiting, password: "第一组", reuse: false)
        try await waitFor("重新输入密码重试") { queue.activeCount == 0 }
        precondition(shown.count == 2 && shown[1] == queue.tasks[0].results)
        queue.clearCompleted()
        print("PASS: complete batch after clearing history, release access, cancel snapshot, upgrade lock and password-safe retry")

        let limit = ArchiveQueue.historyLimit
        try queue.enqueue(Array(repeating: extract(secure), count: limit + 4))
        let running = queue.tasks[0].id
        queue.pause(running)
        for id in queue.tasks.dropFirst().map(\.id) { queue.cancel(id) }
        precondition(queue.tasks.count == limit + 1 && queue.tasks.first?.phase == .paused && queue.activeCount == 1)
        queue.cancel(running)
        try await waitFor("历史裁剪") { queue.activeCount == 0 }
        precondition(queue.tasks.count == limit && queue.tasks.first?.id == running && queue.tasks.allSatisfy(\.phase.terminal))
        queue.clearCompleted()
        precondition(queue.tasks.isEmpty)
        print("PASS: terminal history bounded without pruning live or paused work")
    }

    static func testBulkControls(tool: URL, secure: URL, plain: URL, dest: URL) async throws {
        let grants = ArchiveFolderGrants(defaults: nil)
        var shown = [[URL]]()
        let queue = ArchiveQueue(executable: tool, grants: grants) { shown.append($0) }
        var prefs = ArchivePreferences()
        prefs.limit = 1
        queue.configure(prefs)
        func extract(_ file: URL) -> ArchiveJob {
            ArchiveJob(inputs: [file], destination: dest, format: .zip, level: .normal,
                       name: "批量控制", hideNames: false, extracting: true, here: false)
        }
        try queue.enqueue([extract(secure), extract(plain), extract(plain)])
        queue.pauseAll()
        queue.pauseAll()
        precondition(queue.tasks.map(\.phase) == [.paused, .paused, .paused] && queue.activeCount == 3)
        prefs.limit = 3
        queue.configure(prefs)
        precondition(queue.tasks.allSatisfy { $0.phase == .paused })
        queue.setUpgrading(true)
        queue.resumeAll()
        queue.pauseAll()
        precondition(queue.tasks.allSatisfy { $0.phase == .running })
        try await waitFor("升级等待时允许继续但不允许再次暂停") {
            queue.tasks.map(\.phase) == [.password, .finished, .finished]
        }
        queue.setUpgrading(false)
        let oldSelection = Set(queue.tasks.filter(\.canCancel).map(\.attempt))
        try queue.enqueue([extract(plain)])
        queue.cancelAll(attempts: oldSelection)
        precondition(queue.tasks.map(\.phase) == [.running, .cancelled, .finished, .finished])
        precondition(shown.count == 1 && shown[0] == queue.tasks.suffix(2).flatMap(\.results))
        try await waitFor("确认框不会取消新任务") { queue.activeCount == 0 }
        queue.clearCompleted()

        prefs.limit = 1
        queue.configure(prefs)
        try queue.enqueue([extract(secure), extract(plain), extract(plain)])
        queue.pauseAll()
        queue.cancelAll()
        queue.cancelAll()
        try await waitFor("全部取消清空暂停和排队任务") { queue.activeCount == 0 }
        precondition(queue.tasks.allSatisfy { $0.phase == .cancelled })
        try queue.enqueue([extract(plain)])
        try await waitFor("普通全部取消后仍可新建任务") { queue.activeCount == 0 }
        precondition(queue.tasks.first?.phase == .finished)
        print("PASS: pause queued work, resume during upgrade, scoped confirmations and cancel all without quitting")
    }

    static func testBulkRetry(tool: URL, file: URL, dest: URL) async throws {
        let grants = ArchiveFolderGrants(defaults: nil)
        var shown = [[URL]]()
        let queue = ArchiveQueue(executable: tool, grants: grants) { shown.append($0) }
        var prefs = ArchivePreferences()
        prefs.limit = 1
        queue.configure(prefs)
        let folder = dest.appendingPathComponent("重试源文件夹", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let missing = (1...3).map { folder.appendingPathComponent("输入\($0).txt") }
        func pack(_ file: URL) -> ArchiveJob {
            ArchiveJob(inputs: [file], destination: dest, format: .seven, level: .fast,
                       name: "重试", password: "旧口令", hideNames: true, extracting: false, here: false)
        }
        try queue.enqueue(missing.map(pack) + [pack(file), pack(file)])
        queue.cancel(queue.tasks.last!.id)
        try await waitFor("失败与取消分开") { queue.activeCount == 0 }
        precondition(queue.tasks.map(\.phase) == [.failed, .failed, .failed, .finished, .cancelled])
        let originalAttempts = Set(queue.tasks.map(\.attempt))
        for input in missing.prefix(2) { try Data("重试".utf8).write(to: input) }
        try grants.add(folder)
        try grants.add(dest)
        queue.setUpgrading(true)
        precondition(queue.retryFailed() == 0 && queue.activeCount == 0)
        queue.setUpgrading(false)
        precondition(queue.retryFailed() == 2)
        queue.cancelAll(attempts: originalAttempts)
        precondition(queue.tasks.map(\.phase) == [.password, .password, .failed, .finished, .cancelled])
        precondition(queue.tasks[2].error.contains("无法访问") && !queue.tasks[0].canSharePassword)
        queue.unlock(queue.tasks[0].id, password: "第一个", reuse: true)
        try await waitFor("重试时密码不会跨任务复用") { queue.tasks[0].phase == .finished }
        precondition(queue.tasks[1].phase == .password && shown.count == 1)
        queue.unlock(queue.tasks[1].id, password: "第二个", reuse: true)
        try await waitFor("失败重试仅定位成功重试的项目") { queue.activeCount == 0 }
        precondition(shown.count == 2 && shown[1] == queue.tasks.prefix(2).flatMap(\.results))
        for (i, password) in ["第一个", "第二个"].enumerated() {
            let result = try ArchiveEngine(executable: tool).list(shown[1][i], password: password)
            precondition(result.map(\.path) == [missing[i].lastPathComponent])
        }
        print("PASS: retry failures only, skip unavailable input, isolate passwords, preserve result order and upgrade guard")
    }

    static func main() async throws {
        var sample = ArchiveTask(id: UUID(), title: "样本.zip", detail: "本机临时目录", extracting: true,
                                 encrypted: false, batchCount: 1, phase: .running, progress: 0.5)
        precondition(ArchiveMenuState([sample]).text.contains("50"))
        sample.copyFraction = 0.25
        precondition(ArchiveMenuState([sample]).text.contains("25"))
        precondition(ArchiveMenuState([sample, sample]).text == "2")
        sample.phase = .paused
        precondition(ArchiveMenuState([sample]).symbol == "pause.circle")
        sample.phase = .password
        precondition(ArchiveMenuState([sample]).symbol == "lock.fill")
        sample.phase = .failed
        precondition(ArchiveMenuState([sample]).symbol == "exclamationmark.triangle")
        sample.phase = .finished
        precondition(ArchiveMenuState([sample]) == ArchiveMenuState())
        print("PASS: opt-in menu status for copy, progress, counts, pause, password, failure and idle")
        var meter = ArchiveCopyMeter()
        let initial = meter.update(1024, total: 4096, activeTime: 10)
        let half = meter.update(2048, total: 4096, activeTime: 11)
        let done = meter.update(4096, total: 4096, activeTime: 13)
        precondition(initial.fraction == 0.25 && !initial.text.contains("/秒"))
        precondition(half.fraction == 0.5 && half.text.contains("/秒"))
        precondition(done.fraction == nil && done.text.contains("复制完成"))
        print("PASS: copy phase has separate progress and active throughput, resets before unpacking")
        testCatalog()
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
        await model.start()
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
        precondition(revealed.count == 2 && revealed[1] == queue.tasks[2].results && queue.tasks[2].batchCount == 1)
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
        await model.start()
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
        await model.start()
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

        try await testArchiveModes(tool: tool, files: originals, dest: dest)
        try await testOpenFiles(tool: tool, file: originals[0], dest: dest)
        testPanelSession()
        try await testDirectOpen(tool: tool, secure: protected[0], plain: unpack[0], dest: dest)
        try await testBatchLifetime(tool: tool, secure: protected[0], plain: unpack[0], dest: dest)
        try await testBulkControls(tool: tool, secure: protected[0], plain: unpack[0], dest: dest)
        try await testBulkRetry(tool: tool, file: originals[0], dest: dest)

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
