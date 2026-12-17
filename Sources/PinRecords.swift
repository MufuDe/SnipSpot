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
        map[key] = PinRecord(x: Double(origin.x), y: Double(origin.y), shadow: shadow,
                             w: Double(size.width), h: Double(size.height),
                             edited: edited ? true : nil)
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