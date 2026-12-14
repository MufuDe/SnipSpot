import AppKit

/// 截屏历史：每次出图都留一份 PNG，最多 100 张，菜单里可以一键清空。
enum History {

    static let maxCount = 100

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("SnipSpot/history", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func add(_ image: NSImage) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let url = directory.appendingPathComponent("SnipSpot-\(fmt.string(from: Date())).png")
        try? data.write(to: url)
        prune()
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

    @discardableResult
    static func clear() -> Int {
        let fm = FileManager.default
        let list = files()
        for url in list { try? fm.removeItem(at: url) }
        return list.count
    }

    private static func prune() {
        let list = files()
        guard list.count > maxCount else { return }
        for url in list.dropFirst(maxCount) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}