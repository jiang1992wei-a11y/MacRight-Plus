import Foundation
import Darwin

@main
struct ArchiveEngineTests {
    private static func require(_ ok: @autoclosure () throws -> Bool, _ message: String = #function) rethrows {
        if try !ok() { fatalError(message) }
    }

    /// 在同一临时卷也能稳定走跨卷复制分支，不需要接入外置盘。
    private static func retrySnapshots(_ tool: URL, _ job: ArchiveJob, parts: [URL], expected: Data) throws {
        let fm = FileManager.default
        let cache = ArchiveSnapshotCache()
        let directory = job.destination
        func engine() -> ArchiveEngine {
            ArchiveEngine(executable: tool, snapshots: cache, clone: { _, _ in false })
        }
        func staged() throws -> [URL] {
            try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".MacRight-") }
        }
        func awaitCleanup() throws {
            let deadline = Date().addingTimeInterval(5)
            while try !staged().isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            try require(staged().isEmpty, "重试缓存未回收")
        }
        let total = try parts.reduce(Int64(0)) { count, file in
            count + Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize!)
        }
        var copies = 0
        func attempt(_ secret: String?, shouldCopy: Bool) throws -> [URL] {
            var attempt = job
            attempt.password = secret
            var progress = [Int64]()
            defer {
                if shouldCopy {
                    require(progress.first == 0 && progress.last == total && progress == progress.sorted())
                    copies += 1
                } else { require(progress.isEmpty, "重复复制了整个压缩包") }
            }
            return try engine().run(attempt, onCopyProgress: { bytes, length in
                require(length == total)
                progress.append(bytes)
            }) { _ in }
        }
        func locked(_ secret: String?, shouldCopy: Bool) throws {
            do {
                _ = try attempt(secret, shouldCopy: shouldCopy)
                fatalError("未提示输入正确密码")
            } catch ArchiveFailure.password {}
        }
        try locked(nil, shouldCopy: false)
        try awaitCleanup()
        try locked("wrong", shouldCopy: true)
        try locked("wrong-again", shouldCopy: false)
        let scratch = try staged()
        require(scratch.count == 1)
        let files = try fm.contentsOfDirectory(at: scratch[0], includingPropertiesForKeys: nil)
        require(files.count == parts.count && files.allSatisfy { $0.lastPathComponent.hasPrefix("source.") })
        // 中间副本的任一分卷发生变化，同样不得沿用旧快照。
        try Data([0]).write(to: files[0], options: .atomic)
        try locked("wrong", shouldCopy: true)
        // 替换非首卷，长度和内容不变，仍必须重新检查。
        let last = parts.last!
        try Data(contentsOf: last).write(to: last, options: .atomic)
        try locked("wrong", shouldCopy: true)
        let output = try attempt(job.password, shouldCopy: false)
        try require(Data(contentsOf: output[0].appendingPathComponent("分卷 原件.bin")) == expected)
        try awaitCleanup()
        require(copies == 3)
        try locked("wrong", shouldCopy: true)
        cache.clear()
        try awaitCleanup()
        let cancelled = engine()
        do {
            _ = try cancelled.run(job, onCopyProgress: { _, _ in cancelled.cancel() }) { _ in }
            fatalError("取消后仍继续复制")
        } catch ArchiveFailure.cancelled {}
        try awaitCleanup()
        print("PASS: password preflight, retry reuses checked snapshots, replaced volume, progress and cancellation cleanup")
    }

    private static func checkSpace(_ tool: URL, source: URL, dest: URL) throws {
        let reserve: UInt64 = 16 * 1024 * 1024
        let low = ArchiveEngine(executable: tool, availableSpace: { _ in reserve + 32 * 1024 }, clone: { _, _ in false })
        let warning = DispatchSemaphore(value: 0)
        low.onSpaceWarning = { _ in warning.signal() }
        func job(_ format: ArchiveFormat, input: URL, converting: Bool = false) -> ArchiveJob {
            ArchiveJob(inputs: [input], destination: dest, format: format, level: .fast, name: "空间测试",
                       hideNames: false, extracting: false, here: false, converting: converting)
        }
        func insufficient(_ engine: ArchiveEngine, _ job: ArchiveJob) throws {
            let before = Set(try FileManager.default.contentsOfDirectory(atPath: dest.path))
            do {
                _ = try engine.run(job) { _ in }
                fatalError("预检应当阻止无法落盘的操作")
            } catch ArchiveFailure.message(let text) { require(text == ArchiveEngine.capacityError.localizedDescription) }
            try require(Set(FileManager.default.contentsOfDirectory(atPath: dest.path)) == before)
        }
        try insufficient(low, job(.tar, input: source))
        try insufficient(low, job(.gzip, input: source))
        let packed = try low.run(job(.seven, input: source)) { _ in }[0]
        require(warning.wait(timeout: .now()) == .success, "可能压缩成功的任务只提示空间风险")
        let extraction = ArchiveJob(inputs: [packed], destination: dest, format: .seven, level: .fast, name: "展开",
                                    hideNames: false, extracting: true, here: false)
        try insufficient(low, extraction)
        let sharedDisk = ArchiveEngine(executable: tool, availableSpace: { _ in reserve + 3 * 1024 * 1024 })
        try insufficient(sharedDisk, job(.tar, input: packed, converting: true))
        print("PASS: storage preflight for packing, TAR intermediates, extraction and same-volume conversion")
    }

    private static func checkExport(_ tool: URL, source: URL, to directory: URL, content: Data) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let reader = ArchiveEngine(executable: tool)
        let listing = try reader.listing(source, password: nil)
        let info = listing.info
        require(info.source == source && !info.encrypted && info.volumeCount == 1 && !info.methods.isEmpty)
        try require(info.packedSize == Data(contentsOf: source).count)
        let item = listing.members.first { $0.path == "设计 稿/中文.txt" }!
        let folder = listing.members.first { $0.path == "设计 稿" }!
        let target = directory.appendingPathComponent("指定名.txt")
        let promise = directory.appendingPathComponent("指定目录", isDirectory: true)
        func rejected(_ member: ArchiveMember, _ target: URL, preview: Bool = false,
                      progress: @escaping (Double) -> Void = { _ in }) throws {
            do {
                _ = try reader.export(member, from: info, to: target, password: nil, preview: preview, progress: progress)
                fatalError("无效的单项导出成功")
            } catch is ArchiveFailure {}
        }
        try rejected(folder, promise, preview: true)
        try rejected(ArchiveMember(path: item.path, isDirectory: false, size: ArchiveEngine.previewLimit + 1),
                     target, preview: true)
        try rejected(ArchiveMember(path: item.path, isDirectory: false, size: 1), target)
        try rejected(ArchiveMember(path: "../越界", isDirectory: false, size: 1), target)
        try rejected(ArchiveMember(path: "不存在", isDirectory: false, size: 1), target)
        let cancelled = ArchiveEngine(executable: tool)
        do {
            try cancelled.export(item, from: info, to: target, password: nil) { _ in cancelled.cancel() }
            fatalError("取消后仍导出")
        } catch ArchiveFailure.cancelled {}
        try require(fm.contentsOfDirectory(atPath: directory.path).isEmpty)
        let result = try reader.export(item, from: info, to: target, password: nil, preview: true)
        try require(result == target && Data(contentsOf: target) == content)
        try reader.export(folder, from: info, to: promise, password: nil)
        try require(Data(contentsOf: promise.appendingPathComponent("中文.txt")) == content)
        try require(Set(fm.contentsOfDirectory(atPath: promise.path)) == ["中文.txt", "空目录"])
        for url in [target, promise, promise.appendingPathComponent("中文.txt")] {
            require(getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0)
        }
        try rejected(folder, promise)
        try rejected(item, target)
        let alias = directory.appendingPathComponent("目标链接")
        try fm.createSymbolicLink(at: alias, withDestinationURL: target)
        try rejected(item, alias)
        try require(Data(contentsOf: target) == content)
        let raced = directory.appendingPathComponent("同时写入.txt")
        try rejected(item, raced) { fraction in
            if fraction == 0 { try? Data([7]).write(to: raced, options: .withoutOverwriting) }
        }
        try require(Data(contentsOf: raced) == Data([7]))
        // 同名同长度替换也使预览记录失效。
        try Data(contentsOf: source).write(to: source, options: .atomic)
        try rejected(item, directory.appendingPathComponent("过期.txt"))
        try require(Set(fm.contentsOfDirectory(atPath: directory.path)) == ["指定名.txt", "指定目录", "目标链接", "同时写入.txt"])
        print("PASS: exact item and folder export, preview limits, metadata, quarantine, stale source, races, cancellation and no overwrites")
    }

    static func main() throws {
        let fm = FileManager.default
        let tool = URL(fileURLWithPath: CommandLine.arguments[1])
        let base = fm.temporaryDirectory.appendingPathComponent("MacRight 归档 \(UUID())", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let folder = base.appendingPathComponent("设计 稿", isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("空目录"), withIntermediateDirectories: true)
        let document = folder.appendingPathComponent("中文.txt")
        let content = Data("压缩往返测试".utf8)
        try content.write(to: document)
        let special = base.appendingPathComponent("@输入 * [1].txt")
        try Data([0, 1, 255]).write(to: special)

        func engine() -> ArchiveEngine { ArchiveEngine(executable: tool) }
        func pack(_ format: ArchiveFormat, _ password: String? = nil, level: ArchiveLevel = .normal,
                  inputs: [URL] = [], name: String = "打包 测试", hide: Bool = true) -> ArchiveJob {
            ArchiveJob(inputs: inputs.isEmpty ? [folder, special] : inputs, destination: base, format: format,
                       level: level, name: name, password: password, hideNames: hide, extracting: false, here: false)
        }
        func extract(_ source: URL, _ password: String? = nil, here: Bool = false,
                     name: String = "结果", smart: Bool = false) -> ArchiveJob {
            ArchiveJob(inputs: [source], destination: base, format: .zip, level: .normal, name: name,
                       password: password, hideNames: false, extracting: true, here: here, smart: smart)
        }
        func perform(_ job: ArchiveJob) throws -> [URL] {
            var last = -1.0
            let urls = try engine().run(job) { last = $0 }
            require(last == 1 && urls.isEmpty == job.testing)
            return urls
        }
        func expectFailure(_ job: ArchiveJob, password: Bool = false) throws {
            let before = Set(try fm.contentsOfDirectory(atPath: base.path))
            do {
                _ = try perform(job)
                fatalError("Invalid task succeeded")
            } catch ArchiveFailure.password {
                require(password, "Unexpected password prompt")
            } catch {
                require(!password, "Expected password prompt")
            }
            try require(Set(fm.contentsOfDirectory(atPath: base.path)) == before, "Partial output left behind")
        }
        func systemTar(_ arguments: [String]) throws {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = arguments
            try tar.run()
            tar.waitUntilExit()
            require(tar.terminationStatus == 0)
        }
        func listFails(_ source: URL, password: Bool = false) throws {
            do {
                _ = try engine().list(source, password: nil)
                fatalError("Unexpectedly opened archive")
            } catch ArchiveFailure.password { require(password) }
            catch { require(!password) }
        }
        func verify(_ source: URL, password: String? = nil) throws {
            var job = extract(source, password)
            job.testing = true
            let before = Set(try fm.contentsOfDirectory(atPath: base.path))
            _ = try perform(job)
            try require(Set(fm.contentsOfDirectory(atPath: base.path)) == before)
        }
        let leaf = "设计 稿/中文.txt"
        for type in ArchiveFormat.allCases {
            let url = try perform(pack(type))[0]
            require(url.lastPathComponent == "打包 测试." + type.suffix)
            let result = try perform(extract(url))[0]
            try require(Data(contentsOf: result.appendingPathComponent("设计 稿/中文.txt")) == content)
            try require(Data(contentsOf: result.appendingPathComponent(special.lastPathComponent)) == Data([0, 1, 255]))
            require(fm.fileExists(atPath: result.appendingPathComponent("设计 稿/空目录").path))
            let members = try engine().list(url, password: nil)
            require(members.count == 4 && members.contains(ArchiveMember(path: leaf, isDirectory: false, size: Int64(content.count))))
            require(members.contains { $0.path == "设计 稿/空目录" && $0.isDirectory })
            var partial = extract(url)
            partial.selectedPaths = [leaf]
            let onlyFile = try perform(partial)[0]
            try require(Data(contentsOf: onlyFile.appendingPathComponent(leaf)) == content)
            require(!fm.fileExists(atPath: onlyFile.appendingPathComponent("设计 稿/空目录").path))
            require(!fm.fileExists(atPath: onlyFile.appendingPathComponent(special.lastPathComponent).path))
            partial.selectedPaths = [special.lastPathComponent]
            let literal = try perform(partial)[0]
            try require(fm.contentsOfDirectory(atPath: literal.path) == [special.lastPathComponent])
            partial.selectedPaths = ["设计 稿", leaf]
            let subtree = try perform(partial)[0]
            try require(Data(contentsOf: subtree.appendingPathComponent(leaf)) == content)
            require(fm.fileExists(atPath: subtree.appendingPathComponent("设计 稿/空目录").path))
            require(!fm.fileExists(atPath: subtree.appendingPathComponent(special.lastPathComponent).path))
            try verify(url)
            print("PASS: \(type.rawValue) multiple inputs, Unicode, literal wildcard, empty directory")
        }
        print("PASS: preview, recursive and literal selective extraction, integrity tests across all six archive types")
        let plain = base.appendingPathComponent("打包 测试.zip")
        for paths in [[], ["missing"], ["../outside"], ["/绝对路径"], ["设计 稿/*"], [leaf, "missing"]] {
            var stale = extract(plain)
            stale.selectedPaths = paths
            try expectFailure(stale)
        }
        var to7z = pack(.seven, "目标口令", inputs: [plain], name: "转换")
        to7z.converting = true
        let protected = try perform(to7z)[0]
        try listFails(protected, password: true)
        let secured = try engine().list(protected, password: "目标口令")
        require(secured.contains { $0.path == leaf && $0.encrypted })
        var toTgz = pack(.gzip, inputs: [protected], name: "转换")
        toTgz.converting = true
        try expectFailure(toTgz, password: true)
        toTgz.sourcePassword = "错误口令"
        try expectFailure(toTgz, password: true)
        toTgz.sourcePassword = "目标口令"
        let tgz = try perform(toTgz)[0]
        let initialTree = try engine().list(plain, password: nil)
        try require(Set(engine().list(tgz, password: nil)) == Set(initialTree))
        let restored = try perform(extract(tgz))[0]
        try require(Data(contentsOf: restored.appendingPathComponent(leaf)) == content)
        var rekey = pack(.zip, "target-demo", inputs: [protected], name: "独立口令")
        rekey.converting = true
        rekey.sourcePassword = "目标口令"
        let zip = try perform(rekey)[0]
        try require(engine().list(zip, password: nil).contains { $0.path == leaf && $0.encrypted })
        let locked = try engine().listing(zip, password: nil)
        require(locked.info.encrypted && locked.info.methods.contains { $0.contains("AES") })
        let protectedItem = locked.members.first { $0.path == leaf }!
        let previewFile = base.appendingPathComponent("加密预览.txt")
        for password: String? in [nil, "wrong"] {
            do {
                try engine().export(protectedItem, from: locked.info, to: previewFile, password: password, preview: true)
                fatalError("未输入正确密码时不应产生预览")
            } catch ArchiveFailure.password {}
            require(!fm.fileExists(atPath: previewFile.path))
        }
        try engine().export(protectedItem, from: locked.info, to: previewFile, password: "target-demo", preview: true)
        try require(Data(contentsOf: previewFile) == content)
        try expectFailure(extract(zip, "目标口令"), password: true)
        try verify(zip, password: "target-demo")
        let corruptible = try perform(pack(.zip, level: .store, inputs: [document], name: "校验"))[0]
        var damaged = try Data(contentsOf: corruptible)
        guard let bytes = damaged.range(of: content) else { fatalError("Stored ZIP payload not found") }
        damaged[bytes.lowerBound] ^= 1
        try damaged.write(to: corruptible)
        try require(engine().list(corruptible, password: nil).count == 1)
        var badCRC = extract(corruptible)
        badCRC.testing = true
        try expectFailure(badCRC)
        print("PASS: stale selections, hidden names, format conversion, independent source and target passwords, CRC failure")

        let conversion = engine()
        let beforeCancel = Set(try fm.contentsOfDirectory(atPath: base.path))
        do {
            _ = try conversion.run(toTgz) { if $0 >= 0.45 { conversion.cancel() } }
            fatalError("Cancelled conversion completed")
        } catch ArchiveFailure.cancelled {}
        try require(Set(fm.contentsOfDirectory(atPath: base.path)) == beforeCancel)
        try verify(protected, password: "目标口令")
        let flatFolder = base.appendingPathComponent("多文件清单")
        try fm.createDirectory(at: flatFolder, withIntermediateDirectories: false)
        let many = try (0..<550).map { i in
            let path = flatFolder.appendingPathComponent(String(repeating: "x", count: 190) + " 中文 \(i).txt")
            try content.write(to: path)
            return path
        }
        let all = try perform(pack(.zip, inputs: many, name: "多文件"))[0]
        var convertMany = pack(.seven, inputs: [all], name: "多文件转换")
        convertMany.converting = true
        let converted = try perform(convertMany)[0]
        try require(Set(engine().list(converted, password: nil).map(\.path)) == Set(many.map(\.lastPathComponent)))
        print("PASS: cancelled conversion preserves source and removes staged output, long input lists retain all paths")
        // 真实沙盒会预先标记输出，并禁止覆盖已有标记。命令行测试给独立样例补上输入标记。
        let marked = try perform(pack(.zip, name: "隔离标记"))[0]
        let attribute = "com.apple.quarantine"
        func markDownload(_ file: URL) {
            guard getxattr(file.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) < 0 else { return }
            let mark = Data("0082;66f10000;MacRightTests;".utf8)
            let status = mark.withUnsafeBytes {
                setxattr(file.path, attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE | XATTR_NOFOLLOW)
            }
            require(status == 0)
        }
        markDownload(marked)
        let files = try perform(extract(marked))[0]
        for url in [files, files.appendingPathComponent("设计 稿/中文.txt")] {
            require(getxattr(url.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) > 0)
        }
        print("PASS: quarantine preserved across extraction on output folder and child")
        try checkExport(tool, source: marked, to: base.appendingPathComponent("单项导出"), content: content)
        let largePreview = base.appendingPathComponent("大预览样本.bin")
        try Data().write(to: largePreview)
        let sparse = try FileHandle(forWritingTo: largePreview)
        try sparse.truncate(atOffset: UInt64(ArchiveEngine.previewLimit + 1))
        try sparse.close()
        let oversized = try perform(pack(.zip, level: .fast, inputs: [largePreview], name: "超限样本"))[0]
        let oversizedListing = try engine().listing(oversized, password: nil)
        require(oversizedListing.members[0].size == ArchiveEngine.previewLimit + 1)
        let limitTarget = base.appendingPathComponent("超限目标.bin")
        do {
            try engine().export(oversizedListing.members[0], from: oversizedListing.info,
                                to: limitTarget, password: nil, preview: true)
            fatalError("预览未拒绝超过 64 MiB 的真实条目")
        } catch ArchiveFailure.message(let message) { require(message.contains("64 MiB")) }
        require(!fm.fileExists(atPath: limitTarget.path))
        print("PASS: reject a real ZIP member one byte above the preview limit without creating a preview")
        let system = base.appendingPathComponent("BSD.tar.gz")
        try systemTar(["-czf", system.path, "-C", folder.path, "."])
        let systemResult = try perform(extract(system))[0]
        try require(Data(contentsOf: systemResult.appendingPathComponent(document.lastPathComponent)) == content)
        var single = extract(system)
        single.selectedPaths = [document.lastPathComponent]
        let systemFile = try perform(single)[0]
        try require(Data(contentsOf: systemFile.appendingPathComponent(document.lastPathComponent)) == content)
        let elsewhere = base.appendingPathComponent("BSD")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try systemTar(["-xzf", base.appendingPathComponent("打包 测试.tar.gz").path, "-C", elsewhere.path])
        try require(Data(contentsOf: elsewhere.appendingPathComponent("设计 稿/中文.txt")) == content)
        print("PASS: bidirectional /usr/bin/tar -czf interoperability")
        for (ext, kind) in [("tgz", "gz"), ("tbz", "bz2"), ("tbz2", "bz2"), ("txz", "xz")] {
            let alias = base.appendingPathComponent("简写." + ext)
            try fm.copyItem(at: base.appendingPathComponent("打包 测试.tar." + kind), to: alias)
            try require(Set(engine().list(alias, password: nil)) == Set(initialTree))
        }
        func checkStreams() throws {
            func compress(_ source: URL, to url: URL, kind: String) throws {
                let task = Process()
                task.executableURL = tool
                task.arguments = ["a", "-bso0", "-bsp0", "-sae", "-t" + kind, "--", url.path, source.path]
                try task.run()
                task.waitUntilExit()
                require(task.terminationStatus == 0)
            }
            let name = "单文件 *.txt"
            let original = base.appendingPathComponent(name)
            let prior = Data([42])
            try prior.write(to: original)
            let expected = ArchiveMember(path: name, isDirectory: false, size: Int64(content.count))
            for (ext, kind) in [("gz", "gzip"), ("GZIP", "gzip"), ("bz2", "bzip2"), ("bz", "bzip2"), ("xz", "xz")] {
                let file = original.appendingPathExtension(ext)
                try compress(document, to: file, kind: kind)
                if ext == "gz" {
                    var bytes = try Data(contentsOf: file)
                    require(bytes[3] == 8)
                    let end = bytes[10...].firstIndex(of: 0)!
                    bytes.replaceSubrange(10..<end, with: "../../outside".utf8)
                    try bytes.write(to: file)
                }
                markDownload(file)
                let listing = try engine().listing(file, password: nil)
                require(listing.info.methods == [kind.uppercased()])
                let target = base.appendingPathComponent("流预览-\(ext).txt")
                try engine().export(listing.members[0], from: listing.info, to: target, password: nil, preview: true)
                try require(Data(contentsOf: target) == content)
                try require(engine().list(file, password: nil) == [expected])
                try verify(file)
                let noSpace = ArchiveEngine(executable: tool, availableSpace: { _ in 0 })
                try require(noSpace.list(file, password: nil) == [expected])
                var verifyOnly = extract(file)
                verifyOnly.testing = true
                try require(noSpace.run(verifyOnly) { _ in }.isEmpty)
                var selected = extract(file)
                selected.selectedPaths = ["../outside"]
                try expectFailure(selected)
                selected.selectedPaths = [name]
                let output = try perform(selected)[0].appendingPathComponent(name)
                try require(Data(contentsOf: output) == content)
                require(getxattr(output.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) > 0)
                let here = try perform(extract(file, here: true))[0]
                require(here != original && here.pathExtension == "txt")
                try require(Data(contentsOf: here) == content && Data(contentsOf: original) == prior)
                var convert = pack(.zip, inputs: [file], name: "转存")
                convert.converting = true
                let zip = try perform(convert)[0]
                try require(engine().list(zip, password: nil) == [expected])
                let damaged = base.appendingPathComponent("截断." + ext)
                try Data(contentsOf: file).dropLast(5).write(to: damaged)
                try listFails(damaged)
                try expectFailure(extract(damaged))
                var testing = extract(damaged)
                testing.testing = true
                try expectFailure(testing)
                convert = pack(.zip, inputs: [damaged])
                convert.converting = true
                try expectFailure(convert)
            }
            let empty = base.appendingPathComponent("空文件")
            try Data().write(to: empty)
            let compressed = empty.appendingPathExtension("gz")
            try compress(empty, to: compressed, kind: "gzip")
            let expanded = try perform(extract(compressed, here: true))[0]
            try require(Data(contentsOf: expanded).isEmpty)
            for name in ["错误结构.tar.gz", "错误结构.tgz", "...gz", "伪装.xz"] {
                let invalid = base.appendingPathComponent(name)
                try fm.copyItem(at: original.appendingPathExtension("gz"), to: invalid)
                try listFails(invalid)
                try expectFailure(extract(invalid))
            }
            let task = engine()
            let before = Set(try fm.contentsOfDirectory(atPath: base.path))
            do {
                _ = try task.run(extract(compressed), onTotalBytes: { _ in task.cancel() }) { _ in }
                fatalError("Cancelled stream extraction completed")
            } catch ArchiveFailure.cancelled {}
            try require(Set(fm.contentsOfDirectory(atPath: base.path)) == before)
        }
        try checkStreams()
        print("PASS: compressed TAR aliases, GZ/GZIP/BZ2/BZ/XZ, untrusted header names, selection, conversion, quarantine, collisions and failures")
        for (type, password, hide) in [(ArchiveFormat.zip, "a test!$", false), (.seven, "演示口令", true),
                                       (.seven, "no-header", false)] {
            let url = try perform(pack(type, password, level: .store, hide: hide))[0]
            require(url.lastPathComponent.contains(" 2.") || url.lastPathComponent.contains(" 3."))
            try expectFailure(extract(url), password: true)
            try expectFailure(extract(url, "incorrect"), password: true)
            let result = try perform(extract(url, password, here: true))
            require(result.count == 2)
            let restored = result.first { $0.hasDirectoryPath }!
            require(restored != folder)
            try require(Data(contentsOf: restored.appendingPathComponent("中文.txt")) == content)
            try require(Data(contentsOf: document) == content)
            print("PASS: \(type.rawValue) AES, retry, same-directory collisions, hidden names=\(hide)")
        }
        try expectFailure(pack(.tar, "test"))
        try expectFailure(pack(.zip, "test", inputs: [folder.appendingPathComponent("空目录")]))
        try expectFailure(pack(.zip, name: "../outside"))
        try expectFailure(pack(.zip, inputs: [base]))
        let corrupt = base.appendingPathComponent("损坏.zip")
        try content.write(to: corrupt)
        try expectFailure(extract(corrupt))
        let link = folder.appendingPathComponent("链接")
        try fm.createSymbolicLink(at: link, withDestinationURL: special)
        try expectFailure(pack(.zip))
        let linked = base.appendingPathComponent("links.tar")
        try systemTar(["-cf", linked.path, "-C", base.path, folder.lastPathComponent])
        try listFails(linked)
        try expectFailure(extract(linked))
        try fm.removeItem(at: link)
        try fm.linkItem(at: document, to: link)
        try systemTar(["-cf", linked.path, "-C", base.path, folder.lastPathComponent])
        try expectFailure(extract(linked))
        try fm.removeItem(at: link)
        try systemTar(["-cf", linked.path, "-C", folder.path, document.lastPathComponent, document.lastPathComponent])
        try listFails(linked)
        for prefix in ["../", "/"] {
            try systemTar(["-P", "-cf", linked.path, "-s", ",^中文.txt$,\(prefix)outside,", "-C", folder.path, document.lastPathComponent])
            try expectFailure(extract(linked))
            try listFails(linked)
        }
        print("PASS: traversal and absolute paths, hard links and symbolic links rejected")
        let task = engine()
        do {
            let large = base.appendingPathComponent("大文件")
            try Data(repeating: 74, count: 16 * 1024 * 1024).write(to: large)
            _ = try task.run(pack(.seven, inputs: [large], name: "中止")) { pct in
                if pct >= 0 { task.cancel() }
            }
            fatalError("Cancelled task completed")
        } catch ArchiveFailure.cancelled {}
        require(!fm.fileExists(atPath: base.appendingPathComponent("中止.7z").path))
        try require(!fm.contentsOfDirectory(atPath: base.path).contains { $0.hasPrefix(".MacRight-") })
        print("PASS: cancellation, staging cleanup, links, invalid inputs and corrupt archive")

        let partSource = base.appendingPathComponent("分卷 原件.bin")
        let partData = Data(repeating: 0x5a, count: 2 * 1024 * 1024 + 37)
        try partData.write(to: partSource)
        try checkSpace(tool, source: partSource, dest: base)
        for type in [ArchiveFormat.zip, .seven] {
            let key = type == .zip ? "zip demo" : "分卷示例"
            var job = pack(type, key, level: .store, inputs: [partSource], name: "多卷")
            job.splitMB = 1
            let stale = base.appendingPathComponent("多卷.\(type.suffix).004")
            try content.write(to: stale)
            var total: Int64 = 0
            let parts = try engine().run(job, onTotalBytes: { total = $0 }) { _ in }
            require(total == partData.count && parts.count == 3)
            require(parts.map(\.lastPathComponent) == (1...3).map { "多卷 2.\(type.suffix).00\($0)" })
            try require(Data(contentsOf: parts[0]).count == 1024 * 1024)
            let again = try perform(job)
            require(again.map(\.lastPathComponent) == (1...3).map { "多卷 3.\(type.suffix).00\($0)" })
            try require(Data(contentsOf: stale) == content)
            try expectFailure(extract(parts[0]), password: true)
            try expectFailure(extract(parts[0], "wrong"), password: true)
            try retrySnapshots(tool, extract(parts[0], key), parts: parts, expected: partData)
            let result = try perform(extract(parts[0], key))[0]
            try require(Data(contentsOf: result.appendingPathComponent(partSource.lastPathComponent)) == partData)
            let listing = try engine().listing(parts[0], password: key)
            let listed = listing.members
            require(listed.count == 1 && listed[0].path == partSource.lastPathComponent && listed[0].encrypted)
            require(listing.info.encrypted && listing.info.volumeCount == parts.count && !listing.info.methods.isEmpty)
            try require(listing.info.packedSize == parts.reduce(0) { $0 + Int64(try Data(contentsOf: $1).count) })
            let exported = base.appendingPathComponent("分卷导出-\(type.rawValue).bin")
            try engine().export(listed[0], from: listing.info, to: exported, password: key)
            try require(Data(contentsOf: exported) == partData)
            try Data(contentsOf: parts[2]).write(to: parts[2], options: .atomic)
            let staleExport = base.appendingPathComponent("过期分卷.bin")
            do {
                try engine().export(listed[0], from: listing.info, to: staleExport, password: key)
                fatalError("不应导出已更改的分卷")
            } catch ArchiveFailure.message {}
            require(!fm.fileExists(atPath: staleExport.path))
            var partial = extract(parts[0], key)
            partial.selectedPaths = [partSource.lastPathComponent]
            let partialOutput = try perform(partial)[0]
            try require(Data(contentsOf: partialOutput.appendingPathComponent(partSource.lastPathComponent)) == partData)
            try verify(parts[0], password: key)
            try expectFailure(extract(parts[1], key))
            let hidden = base.appendingPathComponent("移出的卷")
            for index in [1, 2] {
                try fm.moveItem(at: parts[index], to: hidden)
                try expectFailure(extract(parts[0], key))
                if index == 1 {
                    try fm.createSymbolicLink(at: parts[index], withDestinationURL: hidden)
                    try expectFailure(extract(parts[0], key))
                    try fm.removeItem(at: parts[index])
                }
                try fm.moveItem(at: hidden, to: parts[index])
            }
            var one = pack(type, level: .fast, inputs: [special], name: "小文件")
            one.splitMB = 1
            let small = try perform(one)
            require(small.count == 1 && small[0].pathExtension == "001")
            let smallOutput = try perform(extract(small[0]))[0]
            try require(Data(contentsOf: smallOutput.appendingPathComponent(special.lastPathComponent)) == Data([0, 1, 255]))
            print("PASS: \(type.rawValue) encrypted split volumes, set numbering, missing parts, links and single volume")
        }
        var badSplit = pack(.tar)
        badSplit.splitMB = 1
        try expectFailure(badSplit)
        badSplit = pack(.zip)
        badSplit.splitMB = 0
        try expectFailure(badSplit)

        // 同一基名混合单卷和多卷并发写入。逐套检查每个编号及还原后的内容。
        let originalPart = base.appendingPathComponent("并发.zip.002")
        try content.write(to: originalPart)
        let sources = try (0..<4).map { index in
            let source = base.appendingPathComponent("原始数据 \(index).bin")
            try Data(repeating: UInt8(index), count: index * 1024 * 1024 + 17).write(to: source)
            return source
        }
        DispatchQueue.concurrentPerform(iterations: sources.count) { index in
            let job = ArchiveJob(inputs: [sources[index]], destination: base, format: .zip, level: .store,
                                 name: "并发", password: nil, hideNames: false, extracting: false, here: false, splitMB: 1)
            do {
                let parts = try ArchiveEngine(executable: tool).run(job) { _ in }
                require(parts.count == index + 1)
                require(Set(parts.map { $0.deletingPathExtension().lastPathComponent }).count == 1)
            } catch { fatalError("Concurrent split creation failed: \(error)") }
        }
        var results = Set<String>()
        for n in 2...5 {
            let start = base.appendingPathComponent("并发 \(n).zip.001")
            let output = try perform(extract(start))[0]
            let entries = try fm.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
            require(entries.count == 1)
            let source = base.appendingPathComponent(entries[0].lastPathComponent)
            try require(Data(contentsOf: entries[0]) == Data(contentsOf: source))
            results.insert(entries[0].lastPathComponent)
        }
        require(results == Set(sources.map(\.lastPathComponent)))
        try require(Data(contentsOf: originalPart) == content)
        print("PASS: concurrent split publication keeps distinct sets and preserves orphaned volumes")

        let same = folder.lastPathComponent
        let smartSource = try perform(pack(.zip, inputs: [folder], name: same))[0]
        let flat = try perform(extract(smartSource, name: same, smart: true))[0]
        require(flat.lastPathComponent.hasPrefix(same + " "))
        try require(Data(contentsOf: flat.appendingPathComponent("中文.txt")) == content)
        let nested = try perform(extract(smartSource, name: same))[0]
        try require(Data(contentsOf: nested.appendingPathComponent(same + "/中文.txt")) == content)
        let distinct = try perform(extract(smartSource, name: "不同名", smart: true))[0]
        try require(Data(contentsOf: distinct.appendingPathComponent(same + "/中文.txt")) == content)
        let rootFile = try perform(pack(.zip, inputs: [special], name: "单文件"))[0]
        let asFolder = try perform(extract(rootFile, name: special.lastPathComponent, smart: true))[0]
        try require(Data(contentsOf: asFolder.appendingPathComponent(special.lastPathComponent)) == Data([0, 1, 255]))
        print("PASS: smart extraction unwraps one matching folder only and preserves originals")

        let mac = folder.appendingPathComponent("__MACOSX")
        try fm.createDirectory(at: mac, withIntermediateDirectories: false)
        let keep = [".gitignore", "原._资料.bak.txt", "文件 1.txt"]
        let discarded = [".DS_Store", "._中文.txt", "空目录/._有空 格*", "__MACOSX/额外数据"]
        for path in keep + discarded { try content.write(to: folder.appendingPathComponent(path)) }
        var clean = pack(.gzip, inputs: [folder], name: "过滤测试")
        clean.clean = true
        let cleaned = try perform(extract(perform(clean)[0]))[0].appendingPathComponent(same)
        for path in keep {
            try require(Data(contentsOf: cleaned.appendingPathComponent(path)) == content)
        }
        for path in discarded + ["__MACOSX"] {
            require(!fm.fileExists(atPath: cleaned.appendingPathComponent(path).path))
        }
        clean.clean = false
        let raw = try perform(extract(perform(clean)[0]))[0].appendingPathComponent(same)
        for path in discarded { try require(Data(contentsOf: raw.appendingPathComponent(path)) == content) }
        print("PASS: optional recursive Mac metadata exclusions and literal wildcard names")

        for cancelling in [false, true] {
            let running = engine()
            let resumed = DispatchSemaphore(value: 0)
            var paused = false
            do {
                _ = try running.run(pack(.seven, inputs: [partSource], name: "暂停")) { pct in
                    if pct >= 0 && pct < 1 && !paused {
                        paused = true
                        running.pause()
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
                            resumed.signal()
                            if cancelling { running.cancel() } else { running.resume() }
                        }
                    }
                }
                require(!cancelling && paused && resumed.wait(timeout: .now()) == .success)
            } catch ArchiveFailure.cancelled { require(cancelling && paused) }
        }
        require(!fm.fileExists(atPath: base.appendingPathComponent("暂停 2.7z").path))
        try require(!fm.contentsOfDirectory(atPath: base.path).contains { $0.hasPrefix(".MacRight-") })
        print("PASS: pause with resume, cancellation while suspended and staging cleanup")

        // 可选参数指向 libarchive 公开 RAR 测试夹具解码后的本地目录。
        if CommandLine.arguments.count > 2 {
            let fixtures = URL(fileURLWithPath: CommandLine.arguments[2])
            for name in ["rar_subblock", "rar_encryption_header", "rar_encryption_data"] {
                let url = fixtures.appendingPathComponent(name + ".rar")
                let encrypted = name.contains("encryption")
                if encrypted {
                    try expectFailure(extract(url), password: true)
                    try expectFailure(extract(url, "incorrect"), password: true)
                }
                let dest = try perform(extract(url, encrypted ? "12345678" : nil))[0]
                try require(Data(contentsOf: dest.appendingPathComponent(encrypted ? "foo.txt" : "test.txt")).count == (encrypted ? 16 : 20))
                let code = encrypted ? "12345678" : nil
                let listing = try engine().listing(url, password: code)
                let chosen = encrypted ? "foo.txt" : "test.txt"
                let member = listing.members.first { $0.path == chosen }!
                let promised = base.appendingPathComponent(name + ".txt")
                try engine().export(member, from: listing.info, to: promised, password: code)
                try require(Data(contentsOf: promised) == Data(contentsOf: dest.appendingPathComponent(chosen)))
                var selection = extract(url, code)
                selection.selectedPaths = [chosen]
                let result = try perform(selection)[0]
                try require(fm.contentsOfDirectory(atPath: result.path) == [chosen])
                try verify(url, password: code)
                print("PASS: \(name)")
            }
        }
    }
}
