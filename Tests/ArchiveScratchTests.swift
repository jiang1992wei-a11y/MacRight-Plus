import Foundation

@main
struct ArchiveScratchTests {
    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let registry = base.appendingPathComponent("registry", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let observer = ArchiveScratch(root: registry)
        var task: ArchiveScratch? = ArchiveScratch(root: registry)
        let live = try task!.begin(in: base)
        let data = live.appendingPathComponent("content")
        try Data([1,2,3]).write(to: data)
        let stray = base.appendingPathComponent(".MacRight-" + UUID().uuidString)
        try fm.createDirectory(at: stray, withIntermediateDirectories: false)
        precondition(observer.interrupted().isEmpty && fm.fileExists(atPath: data.path))
        let other = try task!.begin(in: base, prefix: ".MacRight-Image-")
        task!.end(other, published: false)
        precondition(!fm.fileExists(atPath: other.path))
        let before = try task!.begin(in: base)
        let published = base.appendingPathComponent("finished")
        try fm.moveItem(at: before, to: published)
        task!.end(before, published: true)
        precondition(fm.fileExists(atPath: published.path))
        task = nil
        let records = observer.interrupted(cleanPrivate: true)
        precondition(records.count == 1 && records[0].directory == live)
        try observer.clean(records[0])
        precondition(!fm.fileExists(atPath: live.path) && fm.fileExists(atPath: stray.path))
        precondition(observer.interrupted().isEmpty)
        print("PASS: scratch leases prevent active cleanup, interrupted work is reclaimable, published results and unregistered folders preserved")

        task = ArchiveScratch(root: registry)
        let swapped = try task!.begin(in: base)
        let privateWork = try task!.begin(in: fm.temporaryDirectory)
        defer { try? fm.removeItem(at: privateWork) }
        task = nil
        let pending = observer.interrupted(cleanPrivate: true)
        precondition(!fm.fileExists(atPath: privateWork.path) && pending.count == 1)
        try fm.moveItem(at: swapped, to: base.appendingPathComponent("old"))
        try fm.createSymbolicLink(at: swapped, withDestinationURL: published)
        do { try observer.clean(pending[0]); preconditionFailure("link replaced scratch") } catch {}
        precondition(fm.fileExists(atPath: published.path))
        try fm.removeItem(at: swapped)
        try fm.createDirectory(at: swapped, withIntermediateDirectories: false)
        do { try observer.clean(pending[0]); preconditionFailure("replaced directory") } catch {}
        precondition(fm.fileExists(atPath: swapped.path))
        print("PASS: private recovery is scoped, changed identity and symlinks cannot be reclaimed")
    }
}
