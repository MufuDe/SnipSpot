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

    /// 每张图带哪些标签：文件名 · 标签（多个用逗号，跟导出清单里的写法一致）
    static func mappingLines(_ files: [URL]) -> [String] {
        var out = ["文件名\t标签"]
        for f in files {
            let tags = PinRecords.tags(f.lastPathComponent)
            guard !tags.isEmpty else { continue }
            out.append("\(f.lastPathComponent)\t\(tags.joined(separator: ","))")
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
