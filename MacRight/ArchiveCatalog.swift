import Foundation

// 目录的全部子项按连续范围索引。选择子文件时不会因其父目录也被勾选而误提取兄弟项目。
struct ArchiveCatalog {
    enum Mark { case all, partial, none }

    let id = UUID()
    let items: [ArchiveMember]
    let containsEncryptedFiles: Bool
    private let ranges: [Range<Int>]
    private let children: [String: [Int]]
    private let leaves: IndexSet
    private(set) var checked: IndexSet
    var folder = ""
    var query = ""
    var mountedRoot: URL?
    var count: Int { leaves.count }
    var all: Bool { checked.count == count }
    var selected: Int { checked.count }
    var currentIsRoot: Bool { folder.isEmpty }
    var hasSelection: Bool { !checked.isEmpty }

    init(_ entries: [ArchiveMember], mountedRoot: URL? = nil) {
        let ordered = entries.map { ($0, $0.path + ($0.isDirectory ? "/" : "")) }
            .sorted { $0.1.utf8.lexicographicallyPrecedes($1.1.utf8) }
        let items = ordered.map(\.0)
        self.items = items
        containsEncryptedFiles = items.contains(where: \.encrypted)
        self.mountedRoot = mountedRoot
        var ranges = items.indices.map { $0..<($0 + 1) }
        var folders: [Int] = []
        var children = [String: [Int]]()
        var terminals = IndexSet()
        for i in items.indices {
            let member = items[i]
            while let parent = folders.last, !member.path.hasPrefix(ordered[parent].1) {
                ranges[parent] = parent..<i
                folders.removeLast()
            }
            children[folders.last.map { items[$0].path } ?? "", default: []].append(i)
            if member.isDirectory { folders.append(i) }
        }
        for parent in folders { ranges[parent] = parent..<items.count }
        for i in items.indices where ranges[i].count == 1 { terminals.insert(i) }
        self.ranges = ranges
        self.children = children
        leaves = terminals
        checked = terminals
    }

    var visible: [Int] {
        let search = query.trimmingCharacters(in: .whitespaces)
        if search.isEmpty { return children[folder] ?? [] }
        return items.indices.filter { items[$0].path.localizedStandardContains(search) }
    }

    mutating func enter(_ index: Int) {
        guard items.indices.contains(index), items[index].isDirectory else { return }
        folder = items[index].path
        query = ""
    }

    func mark(_ index: Int) -> Mark {
        let range = ranges[index]
        let n = checked.count(in: range)
        return n == 0 ? .none : (n == leaves.count(in: range) ? .all : .partial)
    }

    mutating func toggle(_ index: Int) {
        guard ranges.indices.contains(index) else { return }
        let range = ranges[index]
        if mark(index) == .all { checked.remove(integersIn: range) }
        else { checked.formUnion(leaves.intersection(IndexSet(integersIn: range))) }
    }

    mutating func toggleAll() { checked = all ? [] : leaves }

    // 仅返回完整选中的最上层路径。nil 表示整个包，空数组表示未选择。
    var selection: [String]? {
        guard !checked.isEmpty else { return [] }
        if all { return nil }
        var result = [String]()
        var index = 0
        while index < items.count {
            let state = mark(index)
            if state == .all { result.append(items[index].path) }
            index = state == .partial ? index + 1 : ranges[index].upperBound
        }
        return result
    }
}
