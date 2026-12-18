import AppKit

/// 一条"贴图现场"：这张图上次被关掉时贴在哪里、多大、带不带阴影
struct PinRecord: Codable {
    var x: Double
    var y: Double
    var shadow: Bool
    /// 显示宽高（point）。老存档没有这两个字段，解出来是 nil，按原尺寸贴回。
    var w: Double?
    var h: Double?
    /// 这张图在贴图上被标注过（菜单里标出来，也用来判断要不要备份原图）
    var edited: Bool?
    /// 用户打的轻量标签（面板可按标签筛；老存档没有这个字段）
    var tags: [String]?
}

/// 贴图现场的记忆：按截屏历史里的文件名存档，点「最近捕获」时用来原样贴回去
enum PinRecords {

    private static var cache: [String: PinRecord]?

    static var file: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("SnipSpot", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("pin-records.json")
    }

    private static func all() -> [String: PinRecord] {
        if let cache { return cache }
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: file),
              let map = try? JSONDecoder().decode([String: PinRecord].self, from: data) else {
            cache = [:]
            _ = fm
            return [:]
        }
        cache = map
        return map
    }

    private static func flush(_ map: [String: PinRecord]) {
        cache = map
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: file, options: .atomic)
    }

    static func get(_ key: String) -> PinRecord? { all()[key] }

    static func save(_ key: String, origin: NSPoint, shadow: Bool, size: NSSize, edited: Bool) {
        var map = all()
        let oldTags = map[key]?.tags          // 写现场时别把标签洗掉
        map[key] = PinRecord(x: Double(origin.x), y: Double(origin.y), shadow: shadow,
                             w: Double(size.width), h: Double(size.height),
                             edited: edited ? true : nil, tags: oldTags)
        flush(map)
    }

    // MARK: - 标签

    static func tags(_ key: String) -> [String] { all()[key]?.tags ?? [] }

    /// 覆盖式设置标签（空数组 = 清掉）
    static func setTags(_ key: String, _ tags: [String]) {
        var map = all()
        var rec = map[key] ?? PinRecord(x: 0, y: 0, shadow: false, w: nil, h: nil,
                                        edited: nil, tags: nil)
        let clean = tags.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        rec.tags = clean.isEmpty ? nil : Array(Set(clean)).sorted()
        map[key] = rec
        flush(map)
    }

    /// 全部出现过的标签（排序给下拉用）
    static func allTags() -> [String] {
        Array(Set(all().values.compactMap { $0.tags }.flatMap { $0 })).sorted()
    }

    /// 每个标签用了多少次（管理面板按次数排）
    static func tagCounts() -> [(tag: String, count: Int)] {
        var map: [String: Int] = [:]
        for rec in all().values {
            for t in Set(rec.tags ?? []) { map[t, default: 0] += 1 }
        }
        return map.map { (tag: $0.key, count: $0.value) }
                  .sorted { $0.count != $1.count ? $0.count > $1.count : $0.tag < $1.tag }
    }

    /// 全局改一个标签名；目标已存在就合并（去重）。返回被改动的记录数
    @discardableResult
    static func renameTag(_ from: String, to target: String) -> Int {
        let new = target.trimmingCharacters(in: .whitespaces)
        guard !new.isEmpty, new != from else { return 0 }
        var map = all()
        var n = 0
        for (k, var rec) in map {
            guard var t = rec.tags, t.contains(from) else { continue }
            t = Array(Set(t.map { $0 == from ? new : $0 })).sorted()
            rec.tags = t
            map[k] = rec
            n += 1
        }
        if n > 0 { flush(map) }
        return n
    }

    /// 改名后把现场记录与标签搬到新键上
    static func rename(_ oldKey: String, to newKey: String) {
        var map = all()
        guard let rec = map[oldKey] else { return }
        map[newKey] = rec
        map.removeValue(forKey: oldKey)
        flush(map)
    }

    /// 历史被裁剪后，把对应的现场记录也清掉，别让文件无限长
    static func prune(existing: Set<String>) {
        var map = all()
        let before = map.count
        map = map.filter { existing.contains($0.key) }
        if map.count != before { flush(map) }
    }

    /// 用原图覆盖回这条历史之后，标注已经没了，把 ✎ 标记清掉
    static func markUnedited(_ key: String) {
        var map = all()
        guard var rec = map[key] else { return }
        rec.edited = nil
        map[key] = rec
        flush(map)
    }

    static func remove(_ key: String) {
        var map = all()
        guard map.removeValue(forKey: key) != nil else { return }
        flush(map)
    }
}