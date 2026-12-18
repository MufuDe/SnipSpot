import AppKit

/// 标签配色：8 个预设色，深浅色模式各一套；没手动指定的标签按名字哈希固定一个色，
/// 保证同一个标签在任何地方看起来都是同一个颜色。
enum TagPalette {
    struct Entry {
        let key: String
        let name: String
        let light: (CGFloat, CGFloat, CGFloat)   // 0…1
        let dark: (CGFloat, CGFloat, CGFloat)
    }

    static let entries: [Entry] = [
        Entry(key: "blue", name: "蓝", light: (0.165, 0.435, 0.859), dark: (0.435, 0.659, 1.000)),
        Entry(key: "green", name: "绿", light: (0.118, 0.620, 0.353), dark: (0.310, 0.820, 0.541)),
        Entry(key: "orange", name: "橙", light: (0.788, 0.439, 0.102), dark: (1.000, 0.682, 0.322)),
        Entry(key: "red", name: "红", light: (0.765, 0.227, 0.227), dark: (1.000, 0.478, 0.478)),
        Entry(key: "purple", name: "紫", light: (0.478, 0.294, 0.769), dark: (0.718, 0.545, 1.000)),
        Entry(key: "teal", name: "青", light: (0.078, 0.494, 0.549), dark: (0.310, 0.816, 0.863)),
        Entry(key: "pink", name: "粉", light: (0.769, 0.247, 0.525), dark: (1.000, 0.522, 0.745)),
        Entry(key: "gray", name: "灰", light: (0.420, 0.420, 0.420), dark: (0.678, 0.678, 0.678))
    ]

    static var keys: [String] { entries.map { $0.key } }

    static func name(_ key: String) -> String {
        entries.first { $0.key == key }?.name ?? key
    }

    static func entry(_ key: String) -> Entry? { entries.first { $0.key == key } }

    /// 存下来的色（没存返回 nil）
    static func storedKey(for tag: String) -> String? {
        Settings.tagColors[tag]
    }

    /// 实际用的色：存过就用存的，否则按名字哈希
    static func key(for tag: String) -> String {
        if let k = storedKey(for: tag), entry(k) != nil { return k }
        return autoKey(for: tag)
    }

    static func autoKey(for tag: String) -> String {
        var h: UInt64 = 5381
        for b in tag.utf8 { h = (h &* 33) &+ UInt64(b) }
        return keys[Int(h % UInt64(keys.count))]
    }

    static func color(_ key: String) -> NSColor {
        guard let e = entry(key) else { return NSColor.secondaryLabelColor }
        return NSColor(name: nil) { app in
            let dark = app.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let c = dark ? e.dark : e.light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        }
    }

    static func color(for tag: String) -> NSColor { color(key(for: tag)) }

    /// 小圆点小图标（12×12），给菜单用
    static func dot(_ key: String) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let im = NSImage(size: size)
        im.lockFocus()
        color(key).setFill()
        NSBezierPath(ovalIn: NSRect(x: 1.5, y: 1.5, width: 9, height: 9)).fill()
        im.unlockFocus()
        return im
    }

    /// 色块（可带勾），给「管理标签」里的颜色行用
    static func swatch(_ key: String, size: CGFloat = 18, checked: Bool = false) -> NSImage {
        let im = NSImage(size: NSSize(width: size, height: size))
        im.lockFocus()
        color(key).setFill()
        NSBezierPath(ovalIn: NSRect(x: 1, y: 1, width: size - 2, height: size - 2)).fill()
        if checked {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: size * 0.58),
                .foregroundColor: NSColor.white
            ]
            let s = "✓" as NSString
            let sz = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: (size - sz.width) / 2, y: (size - sz.height) / 2),
                   withAttributes: attrs)
        }
        im.unlockFocus()
        return im
    }

    static func setColor(_ key: String?, for tag: String) {
        var m = Settings.tagColors
        if let key, entry(key) != nil { m[tag] = key } else { m.removeValue(forKey: tag) }
        Settings.tagColors = m
    }

    /// 自检用：把某个标签当前用的色报出来
    static func describe(_ tag: String) -> String { "\(tag)=\(key(for: tag))" }

    /// 色块底色的不透明度：浅色背景 16% 刚好，深色背景上会糊成一团，抬到 26%
    static var chipFillAlpha: CGFloat {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? 0.26 : 0.16
    }
}