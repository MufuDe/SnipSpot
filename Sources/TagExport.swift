import AppKit

/// 把标签本身导成一份 txt：换机器 / 做备份时把标签体系带走，而不是只带走图片
enum TagExport {

    /// 标签汇总表：标签 · 张数 · 颜色
    static func tagLines(_ counts: [(tag: String, count: Int)]) -> [String] {
        var out = ["标签\t张数\t颜色"]
        for (tag, n) in counts {
            out.append("\(tag)\t\(n)\t\(TagPalette.name(TagPalette.key(for: tag)))")
        }
        return out
    }

    static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// 像素尺寸 + 修改时间：换机器后文件名对不上时，靠这两样认人
    static func meta(_ url: URL) -> (w: Int, h: Int, date: String) {
        var w = 0, h = 0
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
            h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let d = attrs?[.modificationDate] as? Date
        return (w, h, d.map { dateFormat.string(from: $0) } ?? "")
    }

    /// 内容指纹：缩到 8×8 灰度、按均值二值化成 64 位（16 个十六进制字符）。
    /// 跟文件名、修改时间都无关，同一张图重新存一遍也基本不变——导入时最后一级靠它认人。
    static func fingerprint(_ url: URL) -> String {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return "" }
        let side = 8
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                         bitsPerSample: 8, samplesPerPixel: 1, hasAlpha: false,
                                         isPlanar: false, colorSpaceName: .deviceWhite,
                                         bytesPerRow: side, bitsPerPixel: 8) else { return "" }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: img, size: NSSize(width: side, height: side))
            .draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()

        var vals: [Double] = []
        vals.reserveCapacity(side * side)
        for y in 0..<side {
            for x in 0..<side {
                guard let c = rep.colorAt(x: x, y: y) else { return "" }
                vals.append(Double(c.whiteComponent))
            }
        }
        guard vals.count == side * side else { return "" }
        let avg = vals.reduce(0, +) / Double(vals.count)
        var bits: UInt64 = 0
        for (i, v) in vals.enumerated() where v >= avg { bits |= (UInt64(1) << UInt64(i)) }
        return String(format: "%016llx", bits)
    }

    /// 差分指纹（dHash）：缩到 17×16 灰度，逐行比较相邻像素明暗，得 256 位（64 个十六进制字符）。
    /// 采得比 8×8 细一档——整屏截图里的小控件、图标不至于在缩图时被抹平。
    static func fingerprint2(_ url: URL) -> String {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return "" }
        let w = 17, h = 16
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                         bitsPerSample: 8, samplesPerPixel: 1, hasAlpha: false,
                                         isPlanar: false, colorSpaceName: .deviceWhite,
                                         bytesPerRow: w, bitsPerPixel: 8) else { return "" }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: img, size: NSSize(width: w, height: h))
            .draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()

        var grid = [Double](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                guard let c = rep.colorAt(x: x, y: y) else { return "" }
                grid[y * w + x] = Double(c.whiteComponent)
            }
        }
        var words = [UInt64](repeating: 0, count: 4)
        var i = 0
        for y in 0..<h {
            for x in 0..<(w - 1) {
                if grid[y * w + x] > grid[y * w + x + 1] {
                    words[i / 64] |= (UInt64(1) << UInt64(i % 64))
                }
                i += 1
            }
        }
        return words.map { String(format: "%016llx", $0) }.joined()
    }

    /// 两个指纹差多少位（0 = 一样；64 位指纹满值 64，256 位指纹满值 256）
    static func distance(_ a: String, _ b: String) -> Int {
        let n = a.count
        guard n > 0, n == b.count, n % 16 == 0 else { return max(a.count, b.count) * 4 }
        var total = 0
        var i = a.startIndex
        var j = b.startIndex
        while i < a.endIndex {
            let ai = a.index(i, offsetBy: 16), bj = b.index(j, offsetBy: 16)
            guard let x = UInt64(a[i..<ai], radix: 16), let y = UInt64(b[j..<bj], radix: 16) else {
                return n * 4
            }
            total += (x ^ y).nonzeroBitCount
            i = ai; j = bj
        }
        return total
    }

    /// 判同阈值：64 位指纹 8 位以内、256 位指纹 24 位以内都算同一张
    static func threshold(for count: Int) -> Int { count > 16 ? 24 : 8 }

    /// 每张图带哪些标签：文件名 · 标签 · 尺寸 · 修改时间 · 指纹（均值）· 指纹2（差分）
    static func mappingLines(_ files: [URL]) -> [String] {
        var out = ["文件名\t标签\t尺寸\t修改时间\t指纹\t指纹2"]
        for f in files {
            let tags = PinRecords.tags(f.lastPathComponent)
            guard !tags.isEmpty else { continue }
            let m = meta(f)
            out.append("\(f.lastPathComponent)\t\(tags.joined(separator: ","))\t\(m.w)x\(m.h)\t\(m.date)"
                       + "\t\(fingerprint(f))\t\(fingerprint2(f))")
        }
        return out
    }

    /// 汇总表 + 空行 + 映射表
    static func body(counts: [(tag: String, count: Int)], files: [URL], withMapping: Bool) -> String {
        var lines = tagLines(counts)
        if withMapping {
            lines.append("")
            lines.append(contentsOf: mappingLines(files))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @discardableResult
    static func write(_ text: String, to url: URL) -> Bool {
        (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil
    }

    /// 默认文件名
    static func defaultName(withMapping: Bool) -> String {
        withMapping ? "标签清单-含映射.txt" : "标签清单.txt"
    }
}
