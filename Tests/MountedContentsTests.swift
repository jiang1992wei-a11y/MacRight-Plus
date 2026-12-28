import Foundation
import Darwin

@main
struct MountedContentsTests {
    private static func require(_ check: @autoclosure () throws -> Bool, line: Int = #line) rethrows {
        if try !check() { fatalError("Mounted contents assertion at line \(line)") }
    }

    private static func mustFail(_ action: () throws -> Void, line: Int = #line) {
        do { try action(); fatalError("Unexpected success at line \(line)") } catch {}
    }

    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("映像选择测试-\(UUID())", isDirectory: true)
        let root = base.appendingPathComponent("映像根", isDirectory: true)
        let output = base.appendingPathComponent("输出", isDirectory: true)
        func folder(_ parent: URL, _ name: String) throws -> URL {
            let dir = parent.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let work = try folder(root, "设计 稿")
        let child = try folder(work, "空目录")
        _ = try folder(output, "测试")
        _ = try folder(root, ".Trashes")
        let name = "标题 *.txt"
        let sample = work.appendingPathComponent(name)
        let data = Data(repeating: 0x61, count: 2 * 1024 * 1024 + 5)
        try data.write(to: sample)
        try Data([1]).write(to: work.appendingPathComponent("其他.txt"))
        let binary = root.appendingPathComponent("程序")
        try Data([4,5]).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let image = base.appendingPathComponent("测试.dmg")
        try Data([0]).write(to: image)
        let attr = "com.apple.quarantine"
        if getxattr(image.path, attr, nil, 0, 0, XATTR_NOFOLLOW) < 0 {
            let tag = Data("0082;66f10000;MacRightTests;".utf8)
            let status = tag.withUnsafeBytes { setxattr(image.path, attr, $0.baseAddress, $0.count, 0, XATTR_CREATE | XATTR_NOFOLLOW) }
            require(status == 0)
        }
        let outside = base.appendingPathComponent("外部文件")
        try Data([9]).write(to: outside)
        try fm.createSymbolicLink(at: root.appendingPathComponent("Applications"), withDestinationURL: base)
        try fm.linkItem(at: outside, to: work.appendingPathComponent("硬链接"))
        require(mkfifo(work.appendingPathComponent("管道").path, 0o600) == 0)
        // 不启动外部程序，也不实际挂载磁盘。
        let engine = ArchiveEngine(executable: base.appendingPathComponent("不存在"))
        let list = try engine.listMounted(root)
        require(Set(list.map(\.path)) == ["设计 稿", "设计 稿/空目录", "设计 稿/标题 *.txt", "设计 稿/其他.txt", "程序"])
        require(list.first { $0.path == "设计 稿/标题 *.txt" }?.size == Int64(data.count))
        require(list.first { $0.path == "设计 稿/空目录" }?.isDirectory == true)
        func job(_ paths: [String]? = nil, destination: URL? = nil) -> ArchiveJob {
            ArchiveJob(inputs: [image], destination: destination ?? output, format: .zip, level: .normal, name: "测试",
                       password: nil, hideNames: false, extracting: true, here: false, selectedPaths: paths, mountedRoot: root)
        }
        var progress = -1.0
        let path = "设计 稿/" + name
        var total: Int64?
        let single = try engine.extractMounted(job([path]), onTotalBytes: { total = $0 }) {
            p in require(p >= progress); progress = p
        }[0]
        require(total == Int64(data.count))
        require(progress == 1 && single.lastPathComponent == "测试 2")
        try require(Data(contentsOf: single.appendingPathComponent(path)) == data)
        try require(fm.contentsOfDirectory(atPath: single.appendingPathComponent("设计 稿").path) == [name])
        require(getxattr(single.appendingPathComponent(path).path, attr, nil, 0, 0, XATTR_NOFOLLOW) > 0)
        let selected = try engine.extractMounted(job(["设计 稿", path])) { _ in }[0]
        try require(fm.contentsOfDirectory(atPath: selected.path) == ["设计 稿"])
        require(fm.fileExists(atPath: selected.appendingPathComponent("设计 稿/空目录").path))
        try require(Data(contentsOf: selected.appendingPathComponent("设计 稿/其他.txt")) == Data([1]))
        let all = try engine.extractMounted(job()) { _ in }[0]
        require(fm.isExecutableFile(atPath: all.appendingPathComponent("程序").path))
        require(!fm.fileExists(atPath: all.appendingPathComponent("Applications").path))
        try require(Set(fm.contentsOfDirectory(atPath: all.appendingPathComponent("设计 稿").path)) == [name, "其他.txt", child.lastPathComponent])
        print("PASS: mounted image listing, full and partial extraction, metadata exclusion, quarantine and collisions")

        for invalid in [[], ["../外部文件"], ["/etc/passwd"], ["Applications/外部文件"], ["设计 稿/硬链接"],
                        ["设计 稿/管道"], ["不存在"], ["设计 稿/其他.txt", "../设计 稿"]] {
            mustFail { _ = try engine.extractMounted(job(invalid)) { _ in } }
        }
        mustFail { _ = try engine.extractMounted(job(destination: root)) { _ in } }
        mustFail { _ = try engine.listMounted(root.appendingPathComponent("Applications", isDirectory: true)) }
        mustFail { _ = try engine.extractMounted(job([path])) { fraction in
            if fraction == 0 {
                try! fm.moveItem(at: work, to: base.appendingPathComponent("原目录"))
                try! fm.createSymbolicLink(at: work, withDestinationURL: base)
            }
        } }
        try fm.removeItem(at: work)
        try fm.moveItem(at: base.appendingPathComponent("原目录"), to: work)
        do {
            _ = try engine.extractMounted(job([path])) { p in if p > 0 { engine.cancel() } }
            fatalError("Cancelled copy should not be published")
        } catch ArchiveFailure.cancelled {}
        try require(Set(fm.contentsOfDirectory(atPath: output.path)) == ["测试", "测试 2", "测试 3", "测试 4"])
        try require(Data(contentsOf: sample) == data)
        try require(Data(contentsOf: outside) == Data([9]))
        print("PASS: symlinks, hard links, FIFOs, unsafe paths, replaced parents and cancellation leave no partial result")
    }
}
