import Foundation

/// 把导出的标签清单读回来：汇总表还原配色、映射表把标签贴回文件
///
/// 1.11.52 起映射表多了「尺寸」「修改时间」两列：文件名对不上（换机器、改名）时，
/// 靠尺寸 + 修改时间（±2 分钟）在本机历史里找替身，找到就把标签贴过去。
enum TagImport {

    struct Row {
        var name: String
        var tags: [String]
        var size: String        // "600x400"，没有就是空
        var date: String        // "yyyy-MM-dd HH:mm"，没有就是空
        var hash: String        // 8×8 均值哈希（旧），16 个十六进制字符
        var hash2: String       // 17×16 差分哈希（新），64 个十六进制字符
    }

    struct Plan {
        var colors: [(tag: String, key: String)] = []      // 需要落库的配色（只收和现在不一致的）
        var assigns: [(url: URL, tags: [String])] = []     // 需要写回标签的文件（历史里的）
        var external: [(url: URL, tags: [String], from: String)] = []   // 图片文件夹里对上的（不在历史里）
        var dupNames: [String] = []                        // 文件夹里重名多份，分不清，跳过
        var fuzzy: [(from: String, to: String, by: String)] = []   // 文件名对不上、靠指纹或尺寸+时间认出来的
        var missing: [String] = []                         // 清单里有、本机找不到的文件名
        var newTags: [String] = []                         // 本机从没出现过的标签名
        var empty: Bool { colors.isEmpty && assigns.isEmpty && external.isEmpty }
        /// 没对上的存成一份 txt，让人回头自己找
        func missingText() -> String {
            guard !missing.isEmpty || !dupNames.isEmpty else { return "" }
            var rows = ["文件名\t原因"]
            rows += missing.map { "\($0)\t本机没有同名文件，尺寸和修改时间也没对上" }
            rows += dupNames.map { "\($0)\t图片文件夹里同名多份，分不清是哪张" }
            return rows.joined(separator: "\n") + "\n"
        }

        /// 图片文件夹里对上的那些：文件名、标签、清单里的原名、位置
        func externalText() -> String {
            guard !external.isEmpty else { return "" }
            var rows = ["文件名\t标签\t清单里的名字\t位置"]
            for e in external {
                rows.append("\(e.url.lastPathComponent)\t\(e.tags.joined(separator: ","))\t\(e.from)\t\(e.url.deletingLastPathComponent().path)")
            }
            return rows.joined(separator: "\n") + "\n"
        }
    }

    /// 颜色名（蓝/绿/…）反查色号；认不出来返回 nil
    static func key(forName name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespaces)
        if let hit = TagPalette.entries.first(where: { $0.name == n }) { return hit.key }
        if TagPalette.keys.contains(n) { return n }   // 也认 blue/green 这种英文键
        return nil
    }

    static func parse(_ text: String) -> (colors: [(tag: String, colorName: String)], mapping: [Row]) {
        var colors: [(String, String)] = []
        var mapping: [Row] = []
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
                mapping.append(Row(name: name,
                                   tags: Array(Set(tags)).sorted(),
                                   size: cols.count >= 3 ? cols[2].trimmingCharacters(in: .whitespaces) : "",
                                   date: cols.count >= 4 ? cols[3].trimmingCharacters(in: .whitespaces) : "",
                                   hash: cols.count >= 5 ? cols[4].trimmingCharacters(in: .whitespaces) : "",
                                   hash2: cols.count >= 6 ? cols[5].trimmingCharacters(in: .whitespaces) : ""))
            } else {
                guard cols.count >= 2 else { continue }
                let tag = cols[0].trimmingCharacters(in: .whitespaces)
                guard !tag.isEmpty else { continue }
                colors.append((tag, cols.count >= 3 ? cols[2] : ""))
            }
        }
        return (colors, mapping)
    }

    static func sizeText(_ url: URL) -> String {
        let m = TagExport.meta(url)
        return m.w > 0 ? "\(m.w)x\(m.h)" : ""
    }

    static func dateText(_ url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let d = attrs?[.modificationDate] as? Date else { return "" }
        return TagExport.dateFormat.string(from: d)
    }

    /// 清单里的时间与本机文件的修改时间差在 2 分钟内就算同一张
    static func nearInTime(_ a: String, _ b: String, tolerance: TimeInterval = 120) -> Bool {
        guard !a.isEmpty, !b.isEmpty,
              let da = TagExport.dateFormat.date(from: a),
              let db = TagExport.dateFormat.date(from: b) else { return false }
        return abs(da.timeIntervalSince(db)) <= tolerance
    }

    /// 认得的图片后缀（跟历史面板一致）
    static let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "tif", "tiff", "gif", "bmp", "webp"]

    /// 扫一个文件夹里的图（最多往下 4 层，跳过隐藏项）。换机器后图堆在某个文件夹里时用
    static func images(in dir: URL, maxDepth: Int = 4) -> [URL] {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey],
                                    options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [URL] = []
        for case let url as URL in en {
            if url.pathComponents.count - dir.pathComponents.count > maxDepth { continue }
            guard imageExts.contains(url.pathExtension.lowercased()) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            out.append(url)
        }
        return out.sorted { $0.path < $1.path }
    }

    /// 只看不动：算出要改哪些配色、哪些文件、哪些找不到
    /// - Parameter extra: 额外候选（图片文件夹里扫出来的图），只在历史里没有同名文件时才用
    static func plan(_ text: String, files: [URL], extra: [URL] = []) -> Plan {
        let parsed = parse(text)
        var plan = Plan()
        let existing = Set(PinRecords.allTags())

        // 候选：历史里的 + 图片文件夹里的（同名以历史为准；文件夹内部重名的分不清，不用）
        var byName: [String: URL] = [:]
        var inHistory = Set<String>()
        for f in files {
            let n = f.lastPathComponent.lowercased()
            byName[n] = f
            inHistory.insert(n)
        }
        var extraCount: [String: Int] = [:]
        for f in extra { extraCount[f.lastPathComponent.lowercased(), default: 0] += 1 }
        var extraList: [URL] = []
        for f in extra where !inHistory.contains(f.lastPathComponent.lowercased()) {
            let n = f.lastPathComponent.lowercased()
            if (extraCount[n] ?? 0) > 1 {
                if !plan.dupNames.contains(f.lastPathComponent) { plan.dupNames.append(f.lastPathComponent) }
                continue
            }
            byName[n] = f
            extraList.append(f)
        }

        var claimed = Set<String>()
        // 每张候选图的尺寸 + 时间 + 指纹，后面文件名对不上时挨个试
        let metas = (files + extraList).map { (url: $0, size: sizeText($0), date: dateText($0),
                                               hash: TagExport.fingerprint($0),
                                               hash2: TagExport.fingerprint2($0)) }

        for (tag, colorName) in parsed.colors {
            if !existing.contains(tag) { plan.newTags.append(tag) }
            if let k = key(forName: colorName), TagPalette.storedKey(for: tag) != k {
                plan.colors.append((tag, k))
            }
        }
        for row in parsed.mapping {
            // 先记新标签（哪怕这一条文件找不到，摘要里也要说出来）
            for t in row.tags where !existing.contains(t) && !plan.newTags.contains(t) { plan.newTags.append(t) }

            var target = byName[row.name.lowercased()]
            // 二级：差分指纹（新算法，最硬）；三级：均值指纹（老清单）；四级：尺寸 + 时间
            if target == nil, row.hash2.count >= 16 {
                if let hit = metas.first(where: { m in
                    m.hash2.count == row.hash2.count
                        && TagExport.distance(m.hash2, row.hash2) <= TagExport.threshold(for: row.hash2.count)
                        && !claimed.contains(m.url.path)
                }) {
                    target = hit.url
                    let d = TagExport.distance(hit.hash2, row.hash2)
                    plan.fuzzy.append((row.name, hit.url.lastPathComponent, "差分指纹差 \(d) 位"))
                }
            }
            if target == nil, row.hash.count >= 16 {
                if let hit = metas.first(where: { m in
                    m.hash.count == row.hash.count
                        && TagExport.distance(m.hash, row.hash) <= TagExport.threshold(for: row.hash.count)
                        && !claimed.contains(m.url.path)
                }) {
                    target = hit.url
                    let d = TagExport.distance(hit.hash, row.hash)
                    plan.fuzzy.append((row.name, hit.url.lastPathComponent, "指纹差 \(d) 位"))
                }
            }
            if target == nil, !row.size.isEmpty, !row.date.isEmpty {
                if let hit = metas.first(where: { m in
                    m.size == row.size && nearInTime(m.date, row.date)
                        && !claimed.contains(m.url.path)
                }) {
                    target = hit.url
                    plan.fuzzy.append((row.name, hit.url.lastPathComponent, "尺寸+时间"))
                }
            }
            guard let url = target else { plan.missing.append(row.name); continue }
            claimed.insert(url.path)
            guard PinRecords.tags(url.lastPathComponent).sorted() != row.tags.sorted() else { continue }
            if inHistory.contains(url.lastPathComponent.lowercased()) {
                plan.assigns.append((url, row.tags))
            } else {
                plan.external.append((url, row.tags, row.name))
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
        for e in plan.external { PinRecords.setTags(e.url.lastPathComponent, e.tags) }
        return plan.assigns.count + plan.external.count
    }
}
