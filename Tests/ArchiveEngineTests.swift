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
        func extract(_ source: URL, _ password: String? = nil, here: Bool = false) -> ArchiveJob {
            ArchiveJob(inputs: [source], destination: base, format: .zip, level: .normal, name: "结果",
                       password: password, hideNames: false, extracting: true, here: here)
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
