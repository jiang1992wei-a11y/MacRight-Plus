import Foundation
import Darwin

@main
struct ArchiveEngineTests {
    private static func require(_ ok: @autoclosure () throws -> Bool, _ message: String = #function) rethrows {
        if try !ok() { fatalError(message) }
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
            require(last == 1 && !urls.isEmpty)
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
        for type in ArchiveFormat.allCases {
            let url = try perform(pack(type))[0]
            require(url.lastPathComponent == "打包 测试." + type.suffix)
            let result = try perform(extract(url))[0]
            try require(Data(contentsOf: result.appendingPathComponent("设计 稿/中文.txt")) == content)
            try require(Data(contentsOf: result.appendingPathComponent(special.lastPathComponent)) == Data([0, 1, 255]))
            require(fm.fileExists(atPath: result.appendingPathComponent("设计 稿/空目录").path))
            print("PASS: \(type.rawValue) multiple inputs, Unicode, literal wildcard, empty directory")
        }
        // 真实沙盒会预先标记输出，并禁止覆盖已有标记。命令行测试给独立样例补上输入标记。
        let marked = try perform(pack(.zip, name: "隔离标记"))[0]
        let attribute = "com.apple.quarantine"
        if getxattr(marked.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) < 0 {
            let mark = Data("0082;66f10000;MacRightTests;".utf8)
            let status = mark.withUnsafeBytes {
                setxattr(marked.path, attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE | XATTR_NOFOLLOW)
            }
            require(status == 0)
        }
        let files = try perform(extract(marked))[0]
        for url in [files, files.appendingPathComponent("设计 稿/中文.txt")] {
            require(getxattr(url.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) > 0)
        }
        print("PASS: quarantine preserved across extraction on output folder and child")
        let system = base.appendingPathComponent("BSD.tar.gz")
        try systemTar(["-czf", system.path, "-C", folder.path, "."])
        let systemResult = try perform(extract(system))[0]
        try require(Data(contentsOf: systemResult.appendingPathComponent(document.lastPathComponent)) == content)
        let elsewhere = base.appendingPathComponent("BSD")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try systemTar(["-xzf", base.appendingPathComponent("打包 测试.tar.gz").path, "-C", elsewhere.path])
        try require(Data(contentsOf: elsewhere.appendingPathComponent("设计 稿/中文.txt")) == content)
        print("PASS: bidirectional /usr/bin/tar -czf interoperability")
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
        try expectFailure(extract(linked))
        try fm.removeItem(at: link)
        try fm.linkItem(at: document, to: link)
        try systemTar(["-cf", linked.path, "-C", base.path, folder.lastPathComponent])
        try expectFailure(extract(linked))
        try fm.removeItem(at: link)
        for prefix in ["../", "/"] {
            try systemTar(["-P", "-cf", linked.path, "-s", ",^中文.txt$,\(prefix)outside,", "-C", folder.path, document.lastPathComponent])
            try expectFailure(extract(linked))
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
            let result = try perform(extract(parts[0], key))[0]
            try require(Data(contentsOf: result.appendingPathComponent(partSource.lastPathComponent)) == partData)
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
                print("PASS: \(name)")
            }
        }
    }
}
