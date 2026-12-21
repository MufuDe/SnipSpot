import Foundation

/// 把导出的标签清单读回来：汇总表还原配色、映射表把标签贴回文件
enum TagImport {

    struct Plan {
        var colors: [(tag: String, key: String)] = []      // 需要落库的配色（只收和现在不一致的）
        var assigns: [(url: URL, tags: [String])] = []     // 需要写回标签的文件
        var missing: [String] = []                         // 清单里有、本机找不到的文件名
        var newTags: [String] = []                         // 本机从没出现过的标签名
        var empty: Bool { colors.isEmpty && assigns.isEmpty }
    }

    /// 颜色名（蓝/绿/…）反查色号；认不出来返回 nil
    static func key(forName name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces)
        if let hit = TagPalette.entries.first(where: { $0.name == n }) { return hit.key }
        if TagPalette.keys.contains(n) { return n }   // 也认 blue/green 这种英文键
        return nil
    }

    static func parse(_ text: String) -> (colors: [(tag: String, colorName: String)],
                                          mapping: [(name: String, tags: [String])]) {
        var colors: [(String, String)] = []
        var mapping: [(String, [String])] = []
        var inMapping = false
        for line in text.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let cols = line.components(separatedBy: "\t")
            if cols.count >= 2, cols[0] == "文件名" { inMapping = true; continue }
            if cols.count >= 2, cols[0] == "标签" { continue }
            if inMapping {
                guard cols.count >= 2 else { continue }
                let name = cols[0].trimmingCharacters(in: .whitespaces)
                let tags = cols[1].split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                guard !name.isEmpty, !tags.isEmpty else { continue }
                mapping.append((name, Array(Set(tags)).sorted()))
            } else {
                guard cols.count >= 2 else { continue }
                let tag = cols[0].trimmingCharacters(in: .whitespaces)
                guard !tag.isEmpty else { continue }
                colors.append((tag, cols.count >= 3 ? cols[2] : ""))
            }
        }
        return (colors, mapping)
    }

    /// 只看不动：算出要改哪些配色、哪些文件、哪些找不到
    static func plan(_ text: String, files: [URL]) -> Plan {
        let parsed = parse(text)
        var plan = Plan()
        let existing = Set(PinRecords.allTags())

        var byName: [String: URL] = [:]
        for f in files { byName[f.lastPathComponent.lowercased()] = f }

        for (tag, colorName) in parsed.colors {
            if !existing.contains(tag) { plan.newTags.append(tag) }
            if let k = key(forName: colorName), TagPalette.storedKey(for: tag) != k {
                plan.colors.append((tag, k))
            }
        }
        for (name, tags) in parsed.mapping {
            // 先记新标签（哪怕这一条文件找不到，摘要里也要说出来）
            for t in tags where !existing.contains(t) && !plan.newTags.contains(t) { plan.newTags.append(t) }
            guard let url = byName[name.lowercased()] else { plan.missing.append(name); continue }
            if PinRecords.tags(url.lastPathComponent).sorted() != tags.sorted() {
                plan.assigns.append((url, tags))
            }
        }
        plan.newTags.sort()
        return plan
    }

    /// 真的写下去
    @discardableResult
    static func apply(_ plan: Plan) -> Int {
        for c in plan.colors { TagPalette.setColor(c.key, for: c.tag) }
        for a in plan.assigns { PinRecords.setTags(a.url.lastPathComponent, a.tags) }
        return plan.assigns.count
    }
}
