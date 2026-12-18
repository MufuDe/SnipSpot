import AppKit

/// 把多张历史图竖着拼成一张长图：每张上方一条 18pt 的说明（文件名 · 时间），张间留 8pt 白边，
/// 单页高度超过 20000px 就自动分页（第 2 页起在标题上加「(2/3)」）。
enum Stitch {
    static let gap: CGFloat = 8
    static let captionHeight: CGFloat = 18
    static let maxPageHeight: CGFloat = 20000
    static let maxWidth: CGFloat = 2400

    private static let captionAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 10.5),
        .foregroundColor: NSColor.secondaryLabelColor
    ]

    struct Page {
        let image: NSImage
        let count: Int          // 这一页收了几张
        let height: CGFloat
    }

    /// 按传入顺序从上往下拼（调用方给的是当前排序后的顺序）
    static func compose(_ files: [URL]) -> [Page] {
        struct Tile {
            let url: URL
            let image: NSImage
            let w: CGFloat
            let h: CGFloat
        }
        var tiles: [Tile] = []
        for u in files {
            guard let img = NSImage(contentsOf: u) else { continue }
            let rep = img.representations.max(by: { $0.pixelsWide < $1.pixelsWide })
            let w = CGFloat(rep?.pixelsWide ?? Int(img.size.width))
            let h = CGFloat(rep?.pixelsHigh ?? Int(img.size.height))
            guard w > 0, h > 0 else { continue }
            tiles.append(Tile(url: u, image: img, w: w, h: h))
        }
        guard !tiles.isEmpty else { return [] }

        let targetW = min(maxWidth, max(1, tiles.map { $0.w }.max() ?? 800))
        let heights: [CGFloat] = tiles.map { t in
            max(1, (t.h * targetW / t.w).rounded())
        }

        // 分页：每张占 gap + caption + 图高
        var pages: [[Int]] = []
        var current: [Int] = []
        var used: CGFloat = gap
        for i in tiles.indices {
            let need = gap + captionHeight + heights[i]
            if !current.isEmpty, used + need > maxPageHeight {
                pages.append(current)
                current = []
                used = gap
            }
            current.append(i)
            used += need
        }
        if !current.isEmpty { pages.append(current) }

        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "MM-dd HH:mm"

        return pages.enumerated().map { (pi, idx) -> Page in
            let pageH = max(1, idx.reduce(CGFloat(gap)) { $0 + gap + captionHeight + heights[$1] })
            // 用固定 1x 的位图来画，屏蔽 Retina 的 2x/4x，出图尺寸就是算出来的像素
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                       pixelsWide: Int(targetW.rounded()), pixelsHigh: Int(pageH.rounded()),
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = NSSize(width: targetW, height: pageH)
            let ctx = NSGraphicsContext(bitmapImageRep: rep)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: targetW, height: pageH).fill()

            // 位图上下文是"左下角为原点"，所以从上往下排时要换算 y
            var yTop: CGFloat = gap
            for i in idx {
                let imgTop = yTop + captionHeight
                let imgBottom = imgTop + heights[i]
                tiles[i].image.draw(in: NSRect(x: 0, y: pageH - imgBottom,
                                               width: targetW, height: heights[i]),
                                    from: .zero, operation: .copy, fraction: 1)
                let date = (try? tiles[i].url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? Date()
                var label = tiles[i].url.lastPathComponent + "   " + fmt.string(from: date)
                if pages.count > 1 { label += "   (\(pi + 1)/\(pages.count))" }
                (label as NSString).draw(at: NSPoint(x: 6, y: pageH - yTop - captionHeight + 3),
                                         withAttributes: captionAttrs)
                yTop = imgBottom + gap
            }
            NSGraphicsContext.restoreGraphicsState()

            let image = NSImage(size: NSSize(width: targetW, height: pageH))
            image.addRepresentation(rep)
            return Page(image: image, count: idx.count, height: pageH)
        }
    }

    /// 只算要出几张、多大（给确认框用，不真的画）
    static func plan(_ files: [URL]) -> (pages: Int, height: CGFloat) {
        var widths: [CGFloat] = []
        var heights: [CGFloat] = []
        for u in files {
            guard let img = NSImage(contentsOf: u) else { continue }
            let rep = img.representations.max(by: { $0.pixelsWide < $1.pixelsWide })
            let w = CGFloat(rep?.pixelsWide ?? Int(img.size.width))
            let h = CGFloat(rep?.pixelsHigh ?? Int(img.size.height))
            guard w > 0, h > 0 else { continue }
            widths.append(w); heights.append(h)
        }
        guard !widths.isEmpty else { return (0, 0) }
        let targetW = min(maxWidth, max(1, widths.max()!))
        let scaled = zip(widths, heights).map { max(1, ($0.1 * targetW / $0.0).rounded()) }
        var pages = 1
        var used = gap
        var first = true
        for h in scaled {
            let need = gap + captionHeight + h
            if !first, used + need > maxPageHeight { pages += 1; used = gap }
            used += need
            first = false
        }
        return (pages, used)
    }
}
