import AppKit

/// 按天归档：一天一个 PDF（一页一张图），或者一整天打包成一个 zip
enum DayExport {
    // A4 @72dpi
    static let pageWidth: CGFloat = 595
    static let pageHeight: CGFloat = 842
    static let margin: CGFloat = 36
    static let footerHeight: CGFloat = 28

    struct Day {
        let key: String        // 2026-12-18
        let title: String      // 今天 · 12-18 周五
        let files: [URL]
    }

    /// 把选中的文件按天分组（组内保持传进来的顺序）
    static func days(of files: [URL]) -> [Day] {
        var order: [String] = []
        var map: [String: (date: Date, files: [URL])] = [:]
        for url in files {
            let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date()
            let k = HistoryPanelController.dayKey(d)
            if map[k] == nil {
                order.append(k)
                map[k] = (d, [])
            }
            map[k]!.files.append(url)
        }
        return order.map { k in
            let m = map[k]!
            return Day(key: k, title: HistoryPanelController.dayTitle(m.date), files: m.files)
        }
    }

    /// 一天一个 PDF：正文区等比放一张图，页脚写日期和页码
    @discardableResult
    static func writePDF(_ day: Day, to url: URL) -> Int {
        var box = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return 0 }
        ctx.interpolationQuality = .high

        var pages = 0
        for (i, f) in day.files.enumerated() {
            guard let src = CGImageSourceCreateWithURL(f as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
            ctx.beginPDFPage(nil)

            // 纸面留白
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(box)

            let content = CGRect(x: margin,
                                 y: margin + footerHeight,
                                 width: pageWidth - margin * 2,
                                 height: pageHeight - margin * 2 - footerHeight)
            let s = min(content.width / CGFloat(img.width), content.height / CGFloat(img.height))
            let w = CGFloat(img.width) * s, h = CGFloat(img.height) * s
            ctx.draw(img, in: CGRect(x: content.midX - w / 2, y: content.midY - h / 2,
                                     width: w, height: h))

            // 页脚：左边日期，右边 i / N
            let foot = "\(day.key)    \(i + 1) / \(day.files.count)"
            drawText(foot, at: NSPoint(x: margin, y: margin - 8), size: 9,
                     color: NSColor(white: 0.45, alpha: 1), in: ctx)

            ctx.endPDFPage()
            pages += 1
        }
        ctx.closePDF()
        return pages
    }

    /// 一整天打包：临时目录里放好（重名加 -1），再用 ditto 压成 zip
    @discardableResult
    static func writeZip(_ day: Day, to url: URL) -> Int {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("snipspot-day-\(day.key)-\(UUID().uuidString)")
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        var n = 0
        var used = Set<String>()
        for f in day.files {
            var name = f.lastPathComponent
            if used.contains(name) {
                let base = (name as NSString).deletingPathExtension
                let ext = (name as NSString).pathExtension
                var i = 1
                while used.contains(name) {
                    name = ext.isEmpty ? "\(base)-\(i)" : "\(base)-\(i).\(ext)"
                    i += 1
                }
            }
            used.insert(name)
            if (try? fm.copyItem(at: f, to: tmp.appendingPathComponent(name))) != nil { n += 1 }
        }
        guard n > 0 else { return 0 }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--norsrc", tmp.path, url.path]
        do { try p.run() } catch { return 0 }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? n : 0
    }

    static func pdfName(for key: String) -> String { "截图 \(key).pdf" }
    static func zipName(for key: String) -> String { "截图 \(key).zip" }

    private static func drawText(_ text: String, at p: NSPoint, size: CGFloat,
                                 color: NSColor, in ctx: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size),
            .foregroundColor: color
        ]
        (text as NSString).draw(at: p, withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
    }
}