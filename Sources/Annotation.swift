import AppKit

enum Tool: Int, CaseIterable {
    case rect, ellipse, arrow, pen, text, mosaic, number

    var symbol: String {
        switch self {
        case .rect: return "square"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .pen: return "pencil.tip"
        case .text: return "textformat"
        case .mosaic: return "circle.grid.3x3.fill"
        case .number: return "1.circle.fill"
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
        }
    }
}

struct Annotation {
    var kind: Tool
    var start: NSPoint
    var end: NSPoint
    var points: [NSPoint] = []
    var text: String = ""
    var color: NSColor = .systemRed
    var width: CGFloat = 3
    /// 序号标记的编号（1、2、3…自动递增）
    var number: Int = 0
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
                stroke(path, color: a.color, width: a.width)
            case .ellipse:
                let r = normalized(a.start, a.end)
                stroke(NSBezierPath(ovalIn: r), color: a.color, width: a.width)
            case .arrow:
                drawArrow(from: a.start, to: a.end, color: a.color, width: a.width)
            case .pen:
                guard a.points.count > 1 else { break }
                let path = NSBezierPath()
                path.move(to: a.points[0])
                for p in a.points.dropFirst() { path.line(to: p) }
                path.lineWidth = a.width
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                a.color.setStroke()
                path.stroke()
            case .text:
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: max(14, a.width * 6), weight: .semibold),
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
                // 取样源铺到整张图的位置，再用马赛克矩形剪裁：画面里就是这块被像素化
                if let src = mosaicSource, let ctx = NSGraphicsContext.current {
                    ctx.saveGraphicsState()
                    NSBezierPath(rect: r).addClip()
                    ImageDraw.upright(src, in: imageFrame)
                    ctx.restoreGraphicsState()
                }
            }
            NSGraphicsContext.current?.restoreGraphicsState()
        }
    }

    static func normalized(_ a: NSPoint, _ b: NSPoint) -> NSRect {
        NSRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    static func stroke(_ path: NSBezierPath, color: NSColor, width: CGFloat) {
        path.lineWidth = width
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }

    static func drawArrow(from a: NSPoint, to b: NSPoint, color: NSColor, width: CGFloat) {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = sqrt(dx * dx + dy * dy)
        guard len > 2 else { return }
        let ux = dx / len, uy = dy / len
        let head = max(10, width * 4.5)
        let tip = b
        let base = NSPoint(x: b.x - ux * head, y: b.y - uy * head)
        let left = NSPoint(x: base.x - uy * head * 0.45, y: base.y + ux * head * 0.45)
        let right = NSPoint(x: base.x + uy * head * 0.45, y: base.y - ux * head * 0.45)

        let line = NSBezierPath()
        line.move(to: a)
        line.line(to: NSPoint(x: base.x + ux * head * 0.15, y: base.y + uy * head * 0.15))
        line.lineWidth = width
        line.lineCapStyle = .round
        color.setStroke()
        line.stroke()

        let headPath = NSBezierPath()
        headPath.move(to: tip)
        headPath.line(to: left)
        headPath.line(to: right)
        headPath.close()
        color.setFill()
        headPath.fill()
    }
}