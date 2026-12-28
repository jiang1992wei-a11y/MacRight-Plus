import Foundation

@main
struct DiskImageTests {
    static func main() throws {
        let fm = FileManager.default
        let engine = DiskImageEngine()
        let includeMount = CommandLine.arguments.contains("--mount")
        let base = fm.temporaryDirectory.appendingPathComponent("MacRight-Image-Test-\(UUID().uuidString)", isDirectory: true)
        let folder = base.appendingPathComponent("测试目录", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var mounted = Set<URL>()
        defer {
            for source in mounted { try? DiskImageEngine().eject(source) }
            try? fm.removeItem(at: base)
        }
        let file = folder.appendingPathComponent("空格 样本.txt")
        let content = Data("MacRight+ image test".utf8)
        try content.write(to: file)
        let another = base.appendingPathComponent("x.bin")
        try Data([0, 255, 128]).write(to: another)
        let label = "MR-\(UUID().uuidString.prefix(8))"

        func require(_ condition: @autoclosure () throws -> Bool, _ message: String = #function) throws {
            guard try condition() else { throw ArchiveFailure.message("FAIL: " + message) }
        }

        func fail(_ op: () throws -> Void, password: Bool = false) throws {
            do { try op() }
            catch ArchiveFailure.password { try require(password); return }
            catch { try require(!password); return }
            throw ArchiveFailure.message("意外成功")
        }

        func create(_ type: String, _ mode: String, _ password: String? = nil,
                    source: [URL]? = nil, name: String? = nil) throws -> URL {
            var last = -1.0
            let product = try engine.create(inputs: source ?? [folder, another], destination: base, name: name ?? label,
                                            format: type, mode: mode, password: password) { last = $0 }
            try require(last == 1 && product.pathExtension == type.lowercased())
            return product
        }

        func check(_ url: URL, password: String?, writable: Bool = false) throws {
            try require(try engine.isEncrypted(url) == (password != nil), "encryption")
            if password != nil {
                try fail({ try engine.verify(url, password: nil) }, password: true)
                try fail({ try engine.verify(url, password: "mistake") }, password: true)
            }
            try engine.verify(url, password: password)
            if !includeMount { return }
            let points = try engine.mount(url, password: password)
            mounted.insert(url)
            try require(points.count == 1 && points[0].path.hasPrefix("/Volumes/"), "mount point")
            let root = points[0]
            try require(try engine.mounted()[url.resolvingSymlinksInPath().standardizedFileURL] == points, "mounted list")
            try require(try engine.mount(url, password: password) == points, "duplicate mount")
            try require(try Data(contentsOf: root.appendingPathComponent("测试目录/空格 样本.txt")) == content, "nested")
            try require(try Data(contentsOf: root.appendingPathComponent("x.bin")) == Data([0, 255, 128]), "binary")
            let added = root.appendingPathComponent("写入.txt")
            if writable {
                try content.write(to: added, options: .withoutOverwriting)
                try require(try Data(contentsOf: added) == content, "writable")
            } else {
                try fail { try content.write(to: added, options: .withoutOverwriting) }
            }
            try fail { try engine.eject(root) }
            try engine.eject(url)
            mounted.remove(url)
            try require(try engine.mounted()[url.resolvingSymlinksInPath().standardizedFileURL] == nil, "eject")
        }

        let iso = try create("ISO", "readonly")
        try check(iso, password: nil)
        print("PASS: ISO generation, structural check and data readability")
        let compressed = try create("DMG", "compressed")
        try check(compressed, password: nil)
        let readOnly = try create("DMG", "readonly")
        try require(compressed != readOnly && readOnly.lastPathComponent == label + " 2.dmg")
        try check(readOnly, password: nil)
        let pass = "临时测试 password"
        let protected = try create("DMG", "compressed", pass)
        try check(protected, password: pass)
        print("PASS: DMG compressed, readonly, automatic numbering, AES-256 and password errors")
        if includeMount {
            let writable = try create("DMG", "readwrite")
            try check(writable, password: nil, writable: true)
            let protectedRW = try create("DMG", "readwrite", pass)
            try check(protectedRW, password: pass, writable: true)
            print("PASS: mount, read bytes, write, duplicate mount and eject for ISO + five DMGs")
        }

        try fail { _ = try create("ISO", "readonly", pass) }
        try fail { _ = try create("DMG", "compressed", name: "../invalid") }
        try fail { _ = try create("DMG", "compressed", source: [base]) }
        try fail { _ = try create("DMG", "readonly", source: [file, file]) }
        let link = folder.appendingPathComponent("链接")
        try fm.createSymbolicLink(at: link, withDestinationURL: another)
        try fail { _ = try create("DMG", "compressed", source: [folder]) }
        try fail { try engine.expandReadWrite(compressed, password: nil) }
        let damaged = base.appendingPathComponent("damaged.iso")
        try content.write(to: damaged)
        try fail { try engine.verify(damaged, password: nil) }
        let fake = base.appendingPathComponent("data.dmg")
        try Data(repeating: 0, count: 4096).write(to: fake)
        try fail { try engine.verify(fake, password: nil) }
        let stopped = DiskImageEngine()
        try fail {
            _ = try stopped.create(inputs: [another], destination: base, name: "取消", format: "DMG",
                                   mode: "compressed", password: nil) { _ in stopped.cancel() }
        }
        try require(try fm.contentsOfDirectory(atPath: base.path).allSatisfy { !$0.hasPrefix(".MacRight-Image-") })
        try require(try Data(contentsOf: file) == content)
        print("PASS: disk image type, invalid inputs, links, permissions, cancellation and cleanup")
    }
}
