import Foundation

// 目录的全部子项按连续范围索引。选择子文件时不会因其父目录也被勾选而误提取兄弟项目。
struct ArchiveCatalog: Sendable {
    enum Mark { case all, partial, none }

    let id = UUID()
    let items: [ArchiveMember]
    let containsEncryptedFiles: Bool
    let sourceInfo: ArchiveSourceInfo?
    let fileCount: Int
    let unpackedBytes: Int64
    private let sizePrefix: [UInt64]
    private(set) var selectedBytes: Int64
    private let ranges: [Range<Int>]
    private let children: [String: [Int]]
    private let leaves: IndexSet
    private(set) var checked: IndexSet
    var folder = ""
    var query = ""
    let mountedRoot: URL?
    var count: Int { leaves.count }
    var all: Bool { checked.count == count }
    var selected: Int { checked.count }
    var currentIsRoot: Bool { folder.isEmpty }
    var hasSelection: Bool { !checked.isEmpty }

    init(_ entries: [ArchiveMember], mountedRoot: URL? = nil, preserving prior: ArchiveCatalog? = nil,
         sourceInfo: ArchiveSourceInfo? = nil) {
        let ordered = entries.map { ($0, $0.path + ($0.isDirectory ? "/" : "")) }
            .sorted { $0.1.utf8.lexicographicallyPrecedes($1.1.utf8) }
        let items = ordered.map(\.0)
        self.items = items
        self.sourceInfo = sourceInfo
        containsEncryptedFiles = sourceInfo?.encrypted == true || items.contains(where: \.encrypted)
        var sum: [UInt64] = [0]
        sum.reserveCapacity(items.count + 1)
        var files = 0
        for item in items {
            if !item.isDirectory { files += 1 }
            let size = item.isDirectory ? 0 : UInt64(clamping: item.size)
            let prior = sum.last ?? 0
            sum.append(prior + min(UInt64.max - prior, size))
        }
        fileCount = files
        sizePrefix = sum
        unpackedBytes = Int64(clamping: sum.last ?? 0)
        selectedBytes = unpackedBytes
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
        // 只在同一来源刷新时继承上下文，不能把其他宗卷的勾选套到当前目录。
        guard let prior, prior.mountedRoot == mountedRoot else { return }
        query = prior.query
        folder = prior.folder
        if !folder.isEmpty && children[folder] == nil &&
            !items.contains(where: { $0.path == folder && $0.isDirectory }) {
            repeat { folder = (folder as NSString).deletingLastPathComponent }
            while !folder.isEmpty && children[folder] == nil
        }
        if !prior.all {
            // 按叶子路径恢复局部选择，不选中新出现的同级项或由文件变成的目录。
            var selected = [String: Bool]()
            for index in prior.checked { selected[prior.items[index].path] = prior.items[index].isDirectory }
            checked = []
            for index in terminals where selected[items[index].path] == items[index].isDirectory {
                checked.insert(index)
            }
            updateSize()
        }
    }

    var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var folderContents: [Int] { children[folder] ?? [] }

    // 给同步调用方保留直接查询，视图只在关键词变化时调用下方的异步搜索。
    var visible: [Int] {
        let term = searchTerm
        if term.isEmpty { return folderContents }
        return items.indices.filter { items[$0].path.localizedStandardContains(term) }
    }

    // 快照只持有路径条目。勾选、切换条目或更换预览不会让旧搜索覆盖新状态。
    func search(_ term: String) async throws -> [Int] {
        let task = Task.detached(priority: .userInitiated) { [items] in
            var matches = [Int]()
            for index in items.indices {
                if index.isMultiple(of: 64) { try Task.checkCancellation() }
                if items[index].path.localizedStandardContains(term) { matches.append(index) }
            }
            return matches
        }
        return try await withTaskCancellationHandler(operation: { try await task.value },
                                                     onCancel: { task.cancel() })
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
        updateSize()
    }

    mutating func toggleAll() {
        checked = all ? [] : leaves
        selectedBytes = all ? unpackedBytes : 0
    }

    // 只在勾选改变时按区间计算，列表重绘和输入搜索词都不重复统计每个文件。
    private mutating func updateSize() {
        let bytes = checked.rangeView.reduce(UInt64(0)) { $0 + (sizePrefix[$1.upperBound] - sizePrefix[$1.lowerBound]) }
        selectedBytes = Int64(clamping: bytes)
    }

    enum SearchChoice { case only, add, remove }
    mutating func selectMatches(_ rows: [Int], choice: SearchChoice) {
        guard !rows.isEmpty else { return }
        var matches = IndexSet()
        for row in rows where ranges.indices.contains(row) {
            if !matches.contains(row) { matches.insert(integersIn: ranges[row]) }
        }
        matches.formIntersection(leaves)
        switch choice {
        case .only: checked = matches
        case .add: checked.formUnion(matches)
        case .remove: checked.subtract(matches)
        }
        updateSize()
    }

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
