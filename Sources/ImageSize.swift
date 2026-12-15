import AppKit

/// 历史里的截图 PNG 是按「像素」存的，而 NSImage 会把像素当点数用，
/// 在 Retina 上贴出来就变成 200%（用户看到的 160%）。这里统一折回点数，
/// 保证「点最近捕获 → 贴回」是 100% 大小。
enum ImageSize {
    static func normalized(_ img: NSImage) -> NSImage {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return img }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        guard scale > 1 else { return img }
        let px = CGSize(width: CGFloat(cg.width), height: CGFloat(cg.height))
        // 只有「点数 == 像素」（说明是没缩过的截图）才折
        guard abs(img.size.width - px.width) < 1.5, abs(img.size.height - px.height) < 1.5 else { return img }
        return NSImage(cgImage: cg, size: NSSize(width: px.width / scale, height: px.height / scale))
    }
}
