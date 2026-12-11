import AppKit

/// 统一处理"在 flipped 坐标系里把位图画正"。
///
/// AppKit 的 `NSImage.draw(in:from:operation:fraction:respectFlipped:true,...)` 在
/// flipped 上下文（`isFlipped` 的视图、`NSGraphicsContext(flipped:true)`）里会**上下颠倒**，
/// 之前截图预览、导出、贴图全歪都是这个原因。这里直接用 CGContext 的 CTM 翻一次，
/// 行为确定，不受 AppKit 版本差异影响。
enum ImageDraw {

    static func upright(_ cg: CGImage, in rect: CGRect, interpolation: CGInterpolationQuality = .high) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.interpolationQuality = interpolation
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        ctx.restoreGState()
    }

    static func upright(_ image: NSImage, in rect: CGRect, interpolation: CGInterpolationQuality = .high) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        upright(cg, in: rect, interpolation: interpolation)
    }
}