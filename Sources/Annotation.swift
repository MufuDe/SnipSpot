import AppKit

enum Tool: Int, CaseIterable {
    case rect, ellipse, arrow, pen, text, mosaic, number, highlight

    var symbol: String {
        switch self {
        case .rect: return "square"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .pen: return "pencil.tip"
        case .text: return "textformat"
        case .mosaic: return "circle.grid.3x3.fill"
        case .number: return "1.circle.fill"
        case .highlight: return "highlighter"
        }
    }

    var title: String {
        switch self {
        case .rect: return "矩形"
        case .ellipse: return "椭圆"
        case .arrow: return "箭头"
        case .pen: return "画笔"
        case .text: return "文字"
        case .mosaic: return "马赛克"
        case .number: return "序号"
        case .highlight: return "高亮"
        }
    }
}

/// 线条样式：实线 / 虚线
enum LineStyle: Int {
    case solid, dashed

    var title: String { self == .solid ? "实线" : "虚线" }
    var symbol: String { self == .solid ? "line.diagonal" : "line.diagonal.arrow" }
}

/// 箭头方向：右（终点）/ 左（起点）/ 双头 / 无箭头
enum ArrowHead: Int, CaseIterable {
    case end, start, both, none

    var title: String {
        switch self {
        case .end: return "右箭头"
        case .start: return "左箭头"
        case .both: return "双箭头"
        case .none: return "无箭头"
        }
    }

    var hasEnd: Bool { self == .end || self == .both }
    var hasStart: Bool { self == .start || self == .both }
}

struct Annotation {
    var kind: Tool
    var start: NSPoint
    var end: NSPoint
    var points: [NSPoint] = []
    var text: String = ""
    var color: NSColor = .systemRed
    /// 线宽；马赛克用它当"颗粒大小"（每个马赛克块的边长，单位 pt）
    var width: CGFloat = 3
    /// 序号标记的编号（1、2、3…自动递增）
    var number: Int = 0
    /// 实线 / 虚线（矩形、椭圆、箭头、画笔）
    var lineStyle: LineStyle = .solid
    /// 箭头方向（只有箭头用）
    var arrowHead: ArrowHead = .end
    /// 文字字号，<=0 时退回按线宽推算（兼容旧数据）
    var fontSize: CGFloat = 0
    /// 文字字体名，空串表示系统字体
    var fontName: String = ""
}

enum Palette {
    static let colors: [NSColor] = [.systemRed, .systemYellow, .systemGreen,
                                    .systemBlue, .white, .black]
}

/// 把注解画进当前 NSGraphicsContext（要求坐标系与 OverlayView 一致：原点左上、y 向下）。
enum AnnotationRenderer {

    static func draw(_ list: [Annotation], mosaicSource: NSImage?, imageFrame: NSRect = .zero) {
        for a in list {
            NSGraphicsContext.current?.saveGraphicsState()
            switch a.kind {
            case .rect:
                let r = normalized(a.start, a.end)
                let path = NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3)
                stroke(path, color: a.color, width: a.width, dashed: a.lineStyle == .dashed)
            case .ellipse:
                let r = normalized(a.start, a.end)
                stroke(NSBezierPath(ovalIn: r), color: a.color, width: a.width,
                       dashed: a.lineStyle == .dashed)
            case .arrow:
                drawArrow(from: a.start, to: a.end, color: a.color, width: a.width,
                          dashed: a.lineStyle == .dashed, head: a.arrowHead)
            case .pen:
                guard a.points.count > 1 else { break }
                let path = NSBezierPath()
                path.move(to: a.points[0])
                for p in a.points.dropFirst() { path.line(to: p) }
                path.lineWidth = a.width
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                if a.lineStyle == .dashed { path.setLineDash([max(4, a.width * 3), max(3, a.width * 2)], count: 2, phase: 0) }
                a.color.setStroke()
                path.stroke()
            case .highlight:
                guard a.points.count > 1 else { break }
                let path = NSBezierPath()
                path.move(to: a.points[0])
                for p in a.points.dropFirst() { path.line(to: p) }
                path.lineWidth = a.width
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                if a.lineStyle == .dashed {
                    path.setLineDash([max(4, a.width * 3), max(3, a.width * 2)], count: 2, phase: 0)
                }
                // 马克笔：半透明压在文字上，字还看得清
                a.color.withAlphaComponent(78.0 / 255.0).setStroke()
                path.stroke()
            case .text:
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font(for: a),
                    .foregroundColor: a.color
                ]
                let s = NSString(string: a.text)
                let size = s.size(withAttributes: attrs)
                let origin = NSPoint(x: a.start.x, y: a.start.y - size.height)
                // 描一圈深色底，保证浅色背景上也能看清
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
                shadow.shadowBlurRadius = 2
                shadow.shadowOffset = .zero
                var attrs2 = attrs
                attrs2[.shadow] = shadow
                s.draw(at: origin, withAttributes: attrs2)
            case .number:
                let c = a.start
                let rad: CGFloat = 13
                let circle = NSBezierPath(ovalIn: NSRect(x: c.x - rad, y: c.y - rad,
                                                         width: rad * 2, height: rad * 2))
                a.color.setFill()
                circle.fill()
                let ring = NSBezierPath(ovalIn: NSRect(x: c.x - rad, y: c.y - rad,
                                                       width: rad * 2, height: rad * 2))
                NSColor.white.withAlphaComponent(0.92).setStroke()
                ring.lineWidth = 1.6
                ring.stroke()
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 15, weight: .bold),
                    .foregroundColor: NSColor.white
                ]
                let s = NSString(string: "\(a.number == 0 ? 1 : a.number)")
                let size = s.size(withAttributes: attrs)
                s.draw(at: NSPoint(x: c.x - size.width / 2, y: c.y - size.height / 2),
                       withAttributes: attrs)
            case .mosaic:
                let r = normalized(a.start, a.end)
                if let src = mosaicSource,
                   let cg = src.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    drawMosaic(cg: cg, imageFrame: imageFrame, clip: r, block: a.width)
                }
            }
            NSGraphicsContext.current?.restoreGraphicsState()
        }
    }

    static func normalized(_ a: NSPoint, _ b: NSPoint) -> NSRect {
        NSRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    static func stroke(_ path: NSBezierPath, color: NSColor, width: CGFloat, dashed: Bool = false) {
        path.lineWidth = width
        path.lineJoinStyle = .round
        if dashed { path.setLineDash([max(4, width * 3), max(3, width * 2)], count: 2, phase: 0) }
        color.setStroke()
        path.stroke()
    }

    /// 文字用的字体：优先按字体名，其次系统字体；字号没有就用线宽推
    static func font(for a: Annotation) -> NSFont {
        let size = a.fontSize > 0 ? a.fontSize : max(14, a.width * 6)
        if !a.fontName.isEmpty, let f = NSFont(name: a.fontName, size: size) { return f }
        return NSFont.systemFont(ofSize: size, weight: .semibold)
    }

    /// 马赛克：把底图这一块缩到"颗粒"分辨率再放大贴回来，颗粒由 width 决定
    static func drawMosaic(cg: CGImage, imageFrame: NSRect, clip r: NSRect, block: CGFloat) {
        guard r.width > 1, r.height > 1,
              imageFrame.width > 1, imageFrame.height > 1,
              let ctx = NSGraphicsContext.current?.cgContext else { return }
        let k = CGFloat(cg.width) / imageFrame.width
        var src = CGRect(x: (r.minX - imageFrame.minX) * k,
                         y: (r.minY - imageFrame.minY) * k,
                         width: r.width * k, height: r.height * k).integral
        // 越界的部分夹回图内（选区可能有一小截在屏幕外）
        src = src.intersection(CGRect(x: 0, y: 0, width: CGFloat(cg.width), height: CGFloat(cg.height)))
        guard src.width > 1, src.height > 1, let sub = cg.cropping(to: src) else { return }

        let grain = max(3, block)
        let bw = max(1, Int((r.width / grain).rounded(.up)))
        let bh = max(1, Int((r.height / grain).rounded(.up)))
        guard let small = CGContext(data: nil, width: bw, height: bh,
                                    bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        small.interpolationQuality = .high
        small.translateBy(x: 0, y: CGFloat(bh))
        small.scaleBy(x: 1, y: -1)
        small.draw(sub, in: CGRect(x: 0, y: 0, width: CGFloat(bw), height: CGFloat(bh)))
        guard let tiny = small.makeImage() else { return }

        ctx.saveGState()
        ctx.clip(to: CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height))
        ImageDraw.upright(tiny, in: r, interpolation: .none)
        ctx.restoreGState()
    }

    static func drawArrow(from a: NSPoint, to b: NSPoint, color: NSColor, width: CGFloat,
                          dashed: Bool = false, head: ArrowHead = .end) {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = sqrt(dx * dx + dy * dy)
        guard len > 2 else { return }
        let ux = dx / len, uy = dy / len
        let headLen = max(10, width * 4.5)
        // 线要缩到箭头根部，别从三角里透出来
        var tail = a
        var tip = b
        if head.hasEnd {
            tip = NSPoint(x: b.x - ux * headLen * 0.85, y: b.y - uy * headLen * 0.85)
        }
        if head.hasStart {
            tail = NSPoint(x: a.x + ux * headLen * 0.85, y: a.y + uy * headLen * 0.85)
        }
        if head == .none {
            tail = a
            tip = b
        }

        let line = NSBezierPath()
        line.move(to: tail)
        line.line(to: tip)
        line.lineWidth = width
        line.lineCapStyle = .round
        if dashed { line.setLineDash([max(4, width * 3), max(3, width * 2)], count: 2, phase: 0) }
        color.setStroke()
        line.stroke()

        if head.hasEnd { drawArrowHead(tip: b, ux: ux, uy: uy, len: headLen, color: color) }
        if head.hasStart { drawArrowHead(tip: a, ux: -ux, uy: -uy, len: headLen, color: color) }
    }

    /// 箭头三角：tip 是尖，方向 (ux, uy) 指向尖的外侧
    private static func drawArrowHead(tip: NSPoint, ux: CGFloat, uy: CGFloat,
                                      len: CGFloat, color: NSColor) {
        let base = NSPoint(x: tip.x - ux * len, y: tip.y - uy * len)
        let left = NSPoint(x: base.x - uy * len * 0.45, y: base.y + ux * len * 0.45)
        let right = NSPoint(x: base.x + uy * len * 0.45, y: base.y - ux * len * 0.45)
        let p = NSBezierPath()
        p.move(to: tip)
        p.line(to: left)
        p.line(to: right)
        p.close()
        color.setFill()
        p.fill()
    }
}
