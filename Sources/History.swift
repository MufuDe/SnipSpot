import AppKit
import ImageIO

/// 截屏历史：每次出图都留一份 PNG，最多 100 张、总量不超过 300MB，菜单里可以一键清空。
enum History {

    /// 条数上限：设置里可改（默认 100）
    static var maxCount: Int { Settings.historyMaxCount }
    /// 按容量兜底：长截图单张能到十几 MB，只按张数限制会越攒越大
    /// 想临时改上限可用环境变量 SNIPSPOT_HISTORY_MAX_MB（也方便测试裁剪逻辑）
    static var maxBytes: Int64 {
        if let s = ProcessInfo.processInfo.environment["SNIPSPOT_HISTORY_MAX_MB"], let v = Int64(s), v > 0 {
            return v * 1024 * 1024
        }
        let mb = Settings.historyMaxMB
        return mb <= 0 ? Int64.max : Int64(mb) * 1024 * 1024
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

    /// 改名：只换文件名主干，后缀不变；重名加 -1、-2；原图备份与贴图/标签记录一起搬
    static func rename(_ url: URL, toBase base: String) -> URL? {
        let fm = FileManager.default
        let clean = base.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty else { return nil }
        let ext = url.pathExtension
        var dst = directory.appendingPathComponent("\(clean).\(ext)")
        var i = 1
        while fm.fileExists(atPath: dst.path) {
            dst = directory.appendingPathComponent("\(clean)-\(i).\(ext)")
            i += 1
        }
        do { try fm.moveItem(at: url, to: dst) } catch { return nil }

        let backupOld = originalsDirectory.appendingPathComponent(url.lastPathComponent)
        if fm.fileExists(atPath: backupOld.path) {
            let backupNew = originalsDirectory.appendingPathComponent(dst.lastPathComponent)
            try? fm.removeItem(at: backupNew)
            try? fm.moveItem(at: backupOld, to: backupNew)
        }
        PinRecords.rename(url.lastPathComponent, to: dst.lastPathComponent)
        Log.write("重命名 · \(url.lastPathComponent) → \(dst.lastPathComponent)")
        return dst
    }

    /// 面板里的「重新压缩」：把一张历史图重新编码成 JPEG / HEIC（质量 0.8），省几个 MB
    /// 返回 (省下的字节, 新文件)；转换失败或没变小返回 nil
    static func recompress(_ url: URL, toJPEG: Bool) -> (saved: Int64, url: URL)? {
        let fm = FileManager.default
        guard let before = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
        guard let img = NSImage(contentsOf: url),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }

        let base = url.deletingPathExtension().lastPathComponent
        let ext = toJPEG ? "jpg" : "heic"
        var dst = directory.appendingPathComponent("\(base).\(ext)")
        var i = 1
        while fm.fileExists(atPath: dst.path), dst.lastPathComponent != url.lastPathComponent {
            dst = directory.appendingPathComponent("\(base)-\(i).\(ext)")
            i += 1
        }

        if toJPEG {
            let rep = NSBitmapImageRep(cgImage: cg)
            guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return nil }
            guard (try? data.write(to: dst)) != nil else { return nil }
        } else {
            guard let dest = CGImageDestinationCreateWithURL(dst as CFURL, "public.heic" as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
        }

        guard let after = (try? dst.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, after < before else {
            try? fm.removeItem(at: dst)
            return nil
        }
        // 原图备份跟着改名，不然会变成孤立备份
        let backupOld = originalsDirectory.appendingPathComponent(url.lastPathComponent)
        if fm.fileExists(atPath: backupOld.path) {
            let backupNew = originalsDirectory.appendingPathComponent(dst.lastPathComponent)
            try? fm.removeItem(at: backupNew)
            try? fm.moveItem(at: backupOld, to: backupNew)
        }
        // 贴图位置记录跟着新文件名走
        if let rec = PinRecords.get(url.lastPathComponent) {
            PinRecords.save(dst.lastPathComponent,
                            origin: NSPoint(x: rec.x, y: rec.y), shadow: rec.shadow,
                            size: NSSize(width: rec.w ?? 0, height: rec.h ?? 0),
                            edited: rec.edited ?? false)
            PinRecords.remove(url.lastPathComponent)
        }
        if dst.lastPathComponent != url.lastPathComponent { try? fm.removeItem(at: url) }
        Log.write("重新压缩 · \(url.lastPathComponent) → \(dst.lastPathComponent)（\(before) → \(after) 字节）")
        return (Int64(before) - Int64(after), dst)
    }

    /// 从外面拖进来的图片：拷进历史目录（非 PNG 顺手转成 PNG），返回成功张数
    @discardableResult
    static func importFiles(_ urls: [URL]) -> Int {
        let fm = FileManager.default
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        var n = 0
        for src in urls {
            if src.pathExtension.lowercased() == "png" {
                var dst = directory.appendingPathComponent("SnipSpot-\(fmt.string(from: Date()))-imp.png")
                var i = 1
                while fm.fileExists(atPath: dst.path) {
                    dst = directory.appendingPathComponent(
                        "SnipSpot-\(fmt.string(from: Date()))-imp\(i).png")
                    i += 1
                }
                if (try? fm.copyItem(at: src, to: dst)) != nil { n += 1 }
                else { Log.write("拖入失败 · \(src.lastPathComponent)") }
            } else if let img = NSImage(contentsOf: src), add(img) != nil {
                n += 1
            }
        }
        prune()
        return n
    }

    /// 贴图被标注前的原图备份目录：不进截屏历史列表，也不参与裁剪，只用来「还想看原图」时找回
    static var originalsDirectory: URL {
        let dir = directory.appendingPathComponent("原始", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 第一次在这张图上标注时，把还没被改过的文件留一份；已经有备份就不重复拷
    @discardableResult
    static func backupOriginal(key: String) -> Bool {
        guard !key.isEmpty else { return false }
        let fm = FileManager.default
        let src = directory.appendingPathComponent(key)
        let dst = originalsDirectory.appendingPathComponent(key)
        guard fm.fileExists(atPath: src.path) else { return false }
        if fm.fileExists(atPath: dst.path) { return true }
        do {
            try fm.copyItem(at: src, to: dst)
            Log.write("原图已备份 · \(key)")
            return true
        } catch {
            Log.write("原图备份失败 · \(key)：\(error.localizedDescription)")
            return false
        }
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
        return ((try? fm.contentsOfDirectory(at: directory,
                                             includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { ["png", "jpg", "jpeg", "heic"].contains($0.pathExtension.lowercased()) }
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

    /// 删一条历史（连同它的原图备份和贴图现场记录）
    @discardableResult
    static func delete(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        let fm = FileManager.default
        var ok = false
        let h = directory.appendingPathComponent(key)
        if fm.fileExists(atPath: h.path) { ok = (try? fm.removeItem(at: h)) != nil }
        let b = originalsDirectory.appendingPathComponent(key)
        if fm.fileExists(atPath: b.path) { try? fm.removeItem(at: b) }
        PinRecords.remove(key)
        if ok { Log.write("历史删除 · \(key)") }
        return ok
    }

    /// 原图备份里找不到对应历史的那些（面板底部用来提示「有 N 份孤立备份」）
    static func orphanBackups() -> [URL] {
        let alive = Set(files().map { $0.lastPathComponent })
        let backups = (try? FileManager.default.contentsOfDirectory(
            at: originalsDirectory, includingPropertiesForKeys: nil)) ?? []
        return backups.filter { !alive.contains($0.lastPathComponent) }.sorted {
            $0.lastPathComponent < $1.lastPathComponent
        }
    }

    /// 不管「原图备份永久保留」开关，强制清一次孤立备份（面板上手动点才走这条）
    static func pruneOriginalsForced(existing: Set<String>) {
        let fm = FileManager.default
        for url in orphanBackups() where !existing.contains(url.lastPathComponent) {
            try? fm.removeItem(at: url)
        }
    }

    @discardableResult
    static func clear() -> Int {
        let fm = FileManager.default
        let list = files()
        for url in list { try? fm.removeItem(at: url) }
        // 原图备份跟着一起清，不然「清空历史」之后还占着几百 MB
        let backups = (try? fm.contentsOfDirectory(at: originalsDirectory,
                                                  includingPropertiesForKeys: nil)) ?? []
        for url in backups { try? fm.removeItem(at: url) }
        return list.count
    }

    /// 「用原图替换这条历史」：把备份盖回历史文件，然后删掉备份——这张图不再算标注过
    @discardableResult
    static func promoteOriginal(at key: String) -> Bool {
        guard !key.isEmpty else { return false }
        let fm = FileManager.default
        let src = originalsDirectory.appendingPathComponent(key)
        let dst = directory.appendingPathComponent(key)
        guard fm.fileExists(atPath: src.path) else { return false }
        do {
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.moveItem(at: src, to: dst)
            PinRecords.markUnedited(key)
            Log.write("原图已覆盖回历史 · \(key)")
            return true
        } catch {
            Log.write("原图覆盖失败 · \(key)：\(error.localizedDescription)")
            return false
        }
    }

    /// 清掉没有对应历史文件的原图备份（历史被裁剪或用户删过图）
    static func pruneOriginals(existing: Set<String>) {
        // 勾了「原图备份永久保留」就不动，哪怕对应历史已经被裁掉
        guard !Settings.keepOriginals else { return }
        let fm = FileManager.default
        let backups = (try? fm.contentsOfDirectory(at: originalsDirectory,
                                                  includingPropertiesForKeys: nil)) ?? []
        var removed = 0
        for url in backups where !existing.contains(url.lastPathComponent) {
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        if removed > 0 { Log.write("原图备份已清理 \(removed) 份（对应历史已不在）") }
    }

    /// 新→旧排序，先按张数裁，再按总容量从最旧的开始删
    /// 按当前规则算出「该删哪些」（不改磁盘）：从最旧开始，条数 / 天数 / 大小三道闸
    static func prunePlan() -> (urls: [URL], bytes: Int64) {
        let list = files()                       // 新 → 旧
        let protect = Settings.historyProtectTagged
        func locked(_ url: URL) -> Bool {
            protect && !PinRecords.tags(url.lastPathComponent).isEmpty
        }
        var doomed: [URL] = []
        var kept = list

        let keepDays = Settings.historyKeepDays
        if keepDays > 0 {
            let cutoff = Date().addingTimeInterval(-Double(keepDays) * 86400)
            for url in list.reversed() where !locked(url) {
                let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? Date()
                if d < cutoff {
                    doomed.append(url)
                    kept.removeAll { $0 == url }
                }
            }
        }

        while kept.count > maxCount {
            guard let victim = kept.last(where: { !locked($0) }) else { break }
            doomed.append(victim)
            kept.removeAll { $0 == victim }
        }

        var total: Int64 = kept.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        let limit = maxBytes
        while total > limit {
            guard let victim = kept.last(where: { !locked($0) }) else { break }
            total -= Int64((try? victim.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            doomed.append(victim)
            kept.removeAll { $0 == victim }
        }

        let bytes = doomed.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        return (doomed, bytes)
    }

    /// 执行一次裁剪（用的是同一份计划，所以「预览会删 7 张」就是真删 7 张）
    @discardableResult
    static func prune() -> Int {
        let plan = prunePlan()
        for url in plan.urls { delete(url.lastPathComponent) }
        let alive = Set(files().map { $0.lastPathComponent })
        PinRecords.prune(existing: alive)
        pruneOriginals(existing: alive)
        return plan.urls.count
    }
}

/// 定时自动清理：按「清理规则」里的三道上限，每隔几小时跑一次
enum AutoPrune {
    /// 现在该不该跑（间隔没到就不跑）
    static func due(now: Date = Date()) -> Bool {
        guard Settings.historyAutoPrune, Settings.historyPruneHours > 0 else { return false }
        let last = Settings.historyLastPruneAt
        if last <= 0 { return true }
        return now.timeIntervalSince1970 - last >= Double(Settings.historyPruneHours) * 3600
    }

    /// 跑一次并把「时间 + 删了几张」记下来
    @discardableResult
    static func run(now: Date = Date()) -> Int {
        let n = History.prune()
        Settings.historyLastPruneAt = now.timeIntervalSince1970
        Settings.historyLastPruneCount = n
        if n > 0 { Log.write("自动清理：删了 \(n) 张") }
        return n
    }

    /// 到点才跑（启动时、以及每 10 分钟的心跳各调一次）
    static func tick() {
        guard due() else { return }
        _ = run()
    }

    /// 菜单里显示的一行
    static var summary: String {
        let at = Settings.historyLastPruneAt
        guard at > 0 else { return Settings.historyAutoPrune ? "上次清理：还没跑过" : "自动清理：已关闭" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        let when = f.string(from: Date(timeIntervalSince1970: at))
        return "上次清理：删了 \(Settings.historyLastPruneCount) 张 · \(when)"
    }
}
