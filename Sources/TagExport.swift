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

    /// 每张图带哪些标签：文件名 · 标签 · 尺寸 · 修改时间
    static func mappingLines(_ files: [URL]) -> [String] {
        var out = ["文件名\t标签\t尺寸\t修改时间"]
        for f in files {
            let tags = PinRecords.tags(f.lastPathComponent)
            guard !tags.isEmpty else { continue }
            let m = meta(f)
            out.append("\(f.lastPathComponent)\t\(tags.joined(separator: ","))\t\(m.w)x\(m.h)\t\(m.date)")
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
