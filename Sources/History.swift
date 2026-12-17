import AppKit

/// 截屏历史：每次出图都留一份 PNG，最多 100 张、总量不超过 300MB，菜单里可以一键清空。
enum History {

    static let maxCount = 100
    /// 按容量兜底：长截图单张能到十几 MB，只按张数限制会越攒越大
    /// 想临时改上限可用环境变量 SNIPSPOT_HISTORY_MAX_MB（也方便测试裁剪逻辑）
    static var maxBytes: Int64 {
        if let s = ProcessInfo.processInfo.environment["SNIPSPOT_HISTORY_MAX_MB"], let v = Int64(s), v > 0 {
            return v * 1024 * 1024
        }
        return 300 * 1024 * 1024
    }

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("SnipSpot/history", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    static func add(_ image: NSImage) -> URL? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let url = directory.appendingPathComponent("SnipSpot-\(fmt.string(from: Date())).png")
        try? data.write(to: url)
        prune()
        return url
    }

    /// 把改过的画面写回原来那个历史文件（贴图上标完再关掉，「最近捕获」贴回来要带标注）
    @discardableResult
    static func replace(_ image: NSImage, at key: String) -> Bool {
        guard !key.isEmpty,
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        let url = directory.appendingPathComponent(key)
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Log.write("历史回写失败 · \(key)：\(error.localizedDescription)")
            return false
        }
    }

    static func files() -> [URL] {
        let fm = FileManager.default
        let list = (try? fm.contentsOfDirectory(at: directory,
                                                includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return list.filter { $0.pathExtension.lowercased() == "png" }
            .sorted { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return da > db
            }
    }

    static func count() -> Int { files().count }

    /// 历史目录当前占用（字节）
    static func totalBytes() -> Int64 {
        let fm = FileManager.default
        var sum: Int64 = 0
        for url in files() {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            sum += Int64(size)
        }
        _ = fm
        return sum
    }

    static func sizeText() -> String {
        let bytes = totalBytes()
        let mb = Double(bytes) / 1024 / 1024
        return mb < 0.1 ? "< 0.1 MB" : String(format: "%.1f MB", mb)
    }

    @discardableResult
    static func clear() -> Int {
        let fm = FileManager.default
        let list = files()
        for url in list { try? fm.removeItem(at: url) }
        return list.count
    }

    /// 新→旧排序，先按张数裁，再按总容量从最旧的开始删
    static func prune() {
        let fm = FileManager.default
        var list = files()
        if list.count > maxCount {
            for url in list.dropFirst(maxCount) { try? fm.removeItem(at: url) }
            list = Array(list.prefix(maxCount))
            PinRecords.prune(existing: Set(list.map { $0.lastPathComponent }))
        }
        var total: Int64 = 0
        for url in list {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        guard total > maxBytes else { return }
        for url in list.reversed() {          // 从最旧删起
            guard total > maxBytes else { break }
            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            if (try? fm.removeItem(at: url)) != nil { total -= size }
        }
        PinRecords.prune(existing: Set(files().map { $0.lastPathComponent }))
    }
}