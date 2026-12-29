import Foundation

enum MenuFilter: String, CaseIterable {
    case all = "全部", enabled = "已启用", disabled = "已停用"
}

struct MenuSection: Identifiable {
    let id: String
    let group: MenuEntry?
    let items: [MenuEntry]
    let enabledCount: Int
    let total: Int
    let expanded: Bool
}

/// 设置页使用完整配置分组，不依赖当前访达场景、应用安装状态或扩展缓存。
struct MenuOverview {
    let sections: [MenuSection]
    let total: Int
    let enabledCount: Int

    var visibleIDs: Set<String> {
        Set(sections.lazy.filter(\.expanded).flatMap { $0.items.map(\.id) })
    }

    init(config: Configuration, expanded: Set<String>, query: String, filter: MenuFilter) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtering = !term.isEmpty || filter != .all
        let byParent = Dictionary(grouping: config.entries, by: \.parent)
        var result = [MenuSection]()
        var total = 0, enabledCount = 0

        func append(_ group: MenuEntry?, _ entries: [MenuEntry]) {
            guard let id = group?.id ?? entries.first?.id else { return }
            let groupOn = group?.enabled != false
            let enabled = groupOn ? entries.lazy.filter(\.enabled).count : 0
            total += entries.count
            enabledCount += enabled

            // 筛选只改变可操作的行，保留整组计数。关闭分组不会覆盖子项原来的开关。
            let groupMatches = !term.isEmpty && group?.matchesEditor(term) == true
            let items = filtering ? entries.filter { item in
                let active = groupOn && item.enabled
                guard filter == .all || active == (filter == .enabled) else { return false }
                return term.isEmpty || groupMatches || item.matchesEditor(term)
            } : entries
            if filtering && items.isEmpty && !(entries.isEmpty && groupMatches && filter == .all) { return }
            result.append(MenuSection(id: id, group: group, items: items,
                                      enabledCount: enabled, total: entries.count,
                                      expanded: group == nil || filtering || expanded.contains(id)))
        }

        // 分组前后的一级命令分别展示，筛选后仍使用这段命令原本的首项 ID。
        var loose = [MenuEntry]()
        for entry in byParent[""] ?? [] {
            if entry.kind == .group {
                append(nil, loose)
                loose = []
                append(entry, byParent[entry.id] ?? [])
            } else {
                loose.append(entry)
            }
        }
        append(nil, loose)
        self.sections = result
        self.total = total
        self.enabledCount = enabledCount
    }
}

extension MenuEntry {
    private static let originalCommands = Dictionary(uniqueKeysWithValues:
        Configuration().entries.filter { $0.kind == .command }.map { ($0.id, $0) })

    /// 只在「新建文件」组内简写内置默认名称。编辑和预览始终保留完整标题。
    var editorTitle: String {
        guard kind == .command, parent == "files", title.hasPrefix("新建"),
              Self.originalCommands[id]?.title == title else { return title }
        return title.dropFirst(2).trimmingCharacters(in: .whitespaces)
    }

    var editorSuffix: String {
        if kind == .template {
            let suffix = (filename as NSString).pathExtension
            return suffix.isEmpty ? "" : "." + suffix
        }
        // 内置固定文件类型的命令 ID 即扩展名；自定义文件在创建时才确定后缀。
        guard kind == .command, id != "custom", Self.originalCommands[id]?.parent == "files" else { return "" }
        return "." + id
    }

    fileprivate func matchesEditor(_ term: String) -> Bool {
        title.localizedCaseInsensitiveContains(term) ||
        filename.localizedCaseInsensitiveContains(term) ||
        bundleID.localizedCaseInsensitiveContains(term) ||
        (kind == .command && id.localizedCaseInsensitiveContains(term)) ||
        editorSuffix.localizedCaseInsensitiveContains(term) ||
        extensions?.contains { ("." + $0).localizedCaseInsensitiveContains(term) } == true
    }
}
