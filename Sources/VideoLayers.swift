import AppKit
import AVFoundation
import QuartzCore


// MARK: - 画面标注（箭头 / 矩形 / 椭圆 / 高亮）

enum VShape: Int, CaseIterable {
    case arrow, rect, ellipse, highlight

    var title: String {
        switch self {
        case .arrow: return "箭头"
        case .rect: return "矩形"
        case .ellipse: return "椭圆"
        case .highlight: return "高亮"
        }
    }

    var symbol: String {
        switch self {
        case .arrow: return "arrow.up.right"
        case .rect: return "rectangle"
        case .ellipse: return "circle"
        case .highlight: return "highlighter"
        }
    }
}

/// 画一条标注。预览（y 向下的 NSView）和导出（y 向上的位图）共用这一份代码，
/// 只是 flipY 不同，保证「看到什么就导出什么」。
enum VDraw {

    /// 高亮笔透明度，和截图工具一致：78/255 ≈ 31%
    static let highlightAlpha: CGFloat = 78.0 / 255.0

    static func width(_ l: VLayer, height: CGFloat) -> CGFloat {
        max(1.5, height * min(max(l.strokeWidth, 0.0008), 0.12))
    }

    /// 虚线节奏跟截图工具一致：段 max(4, w*3) / 空 max(3, w*2)
    static func dash(_ path: NSBezierPath, w: CGFloat, dashed: Bool) {
        guard dashed else { return }
        let pattern: [CGFloat] = [max(4, w * 3), max(3, w * 2)]
        path.setLineDash(pattern, count: pattern.count, phase: 0)
    }

    /// 箭头三角头，tip 是尖端，dir 是尖端朝向（单位向量）
    static func arrowHeadPath(tip: NSPoint, dir: (CGFloat, CGFloat), w: CGFloat) -> NSBezierPath {
        let head = max(11, w * 4.4)
        let half = head * 0.42
        let bx = tip.x - dir.0 * head, by = tip.y - dir.1 * head
        let p = NSBezierPath()
        p.move(to: tip)
        p.line(to: NSPoint(x: bx - dir.1 * half, y: by + dir.0 * half))
        p.line(to: NSPoint(x: bx + dir.1 * half, y: by - dir.0 * half))
        p.close()
        return p
    }

    static func draw(_ l: VLayer, in rect: NSRect, flipY: Bool) {
        guard rect.width > 1, rect.height > 1 else { return }
        func pt(_ p: CGPoint) -> NSPoint {
            let y = flipY ? (1 - p.y) : p.y
            return NSPoint(x: rect.minX + p.x * rect.width, y: rect.minY + y * rect.height)
        }
        let w = width(l, height: rect.height)
        let color = l.stroke

        switch l.shape {
        case .rect, .ellipse:
            let a = pt(l.p1), b = pt(l.p2)
            let r = NSRect(x: min(a.x, b.x), y: min(a.y, b.y),
                           width: abs(b.x - a.x), height: abs(b.y - a.y))
            guard r.width > 1, r.height > 1 else { return }
            let path = l.shape == .rect ? NSBezierPath(rect: r) : NSBezierPath(ovalIn: r)
            path.lineWidth = w
            dash(path, w: w, dashed: l.dashed)
            color.setStroke()
            path.stroke()

        case .highlight:
            let path = NSBezierPath()
            path.move(to: pt(l.p1))
            path.line(to: pt(l.p2))
            path.lineWidth = w
            path.lineCapStyle = .round
            dash(path, w: w, dashed: l.dashed)
            color.withAlphaComponent(highlightAlpha).setStroke()
            path.stroke()

        case .arrow:
            let a = pt(l.p1), b = pt(l.p2)
            let dx = b.x - a.x, dy = b.y - a.y
            let len = sqrt(dx * dx + dy * dy)
            guard len > 1 else { return }
            let ux = dx / len, uy = dy / len
            let headLen = min(max(11, w * 4.4), len * 0.9)
            let atEnd = l.head == 0 || l.head == 2
            let atStart = l.head == 1 || l.head == 2
            let trim = headLen * 0.85

            let line = NSBezierPath()
            line.move(to: NSPoint(x: a.x + (atStart ? ux * trim : 0), y: a.y + (atStart ? uy * trim : 0)))
            line.line(to: NSPoint(x: b.x - (atEnd ? ux * trim : 0), y: b.y - (atEnd ? uy * trim : 0)))
            line.lineWidth = w
            line.lineCapStyle = .round
            dash(line, w: w, dashed: l.dashed)
            color.setStroke()
            line.stroke()

            color.setFill()
            if atEnd { arrowHeadPath(tip: b, dir: (ux, uy), w: w).fill() }
            if atStart { arrowHeadPath(tip: a, dir: (-ux, -uy), w: w).fill() }
        }
    }

    /// 导出用：把这一条标注画成整幅画布大小的透明位图（位置/粗细都不随时间变，所以每条只渲染一次）
    static func image(_ l: VLayer, canvas: CGSize) -> CIImage? {
        let w = Int(canvas.width.rounded()), h = Int(canvas.height.rounded())
        guard w > 1, h > 1,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.cgContext.setShouldAntialias(true)
            draw(l, in: NSRect(origin: .zero, size: canvas), flipY: false)
            ctx.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = rep.cgImage else { return nil }
        return CIImage(cgImage: cg)
    }

    /// 包住一条标注的归一化矩形（点选用，带一点外扩）
    static func bounds(_ l: VLayer, pad: CGFloat = 0.02) -> CGRect {
        let x = min(l.p1.x, l.p2.x), y = min(l.p1.y, l.p2.y)
        let w = abs(l.p2.x - l.p1.x), h = abs(l.p2.y - l.p1.y)
        return CGRect(x: x - pad, y: y - pad, width: w + pad * 2, height: h + pad * 2)
    }
}

// MARK: - 图层模型

struct VLayer {
    enum Kind: Int, CaseIterable {
        case zoom, text, blur, speed, freeze, draw
        var title: String {
            switch self {
            case .zoom: return "缩放"
            case .text: return "文字"
            case .blur: return "遮挡"
            case .speed: return "速度"
            case .freeze: return "冻结"
            case .draw: return "标注"
            }
        }
        var symbol: String {
            switch self {
            case .zoom: return "plus.magnifyingglass"
            case .text: return "textformat"
            case .blur: return "eye.slash"
            case .speed: return "speedometer"
            case .freeze: return "pause.circle"
            case .draw: return "pencil.tip"
            }
        }
        var color: NSColor {
            switch self {
            case .zoom: return NSColor(srgbRed: 0.36, green: 0.62, blue: 1.0, alpha: 1)
            case .text: return NSColor(srgbRed: 0.98, green: 0.72, blue: 0.31, alpha: 1)
            case .blur: return NSColor(srgbRed: 0.55, green: 0.55, blue: 0.62, alpha: 1)
            case .speed: return NSColor(srgbRed: 0.42, green: 0.85, blue: 0.60, alpha: 1)
            case .freeze: return NSColor(srgbRed: 0.92, green: 0.45, blue: 0.72, alpha: 1)
            case .draw: return NSColor(srgbRed: 1.0, green: 0.40, blue: 0.30, alpha: 1)
            }
        }
    }

    var kind: Kind
    var start: Double
    var duration: Double
    var scale: CGFloat = 1.8                  // 缩放倍数
    var focus = CGPoint(x: 0.5, y: 0.5)       // 缩放中心（归一化，0–1，左下原点）
    var text: String = "文字"
    var fontSize: CGFloat = 30
    var textPos = CGPoint(x: 0.5, y: 0.18)    // 文字位置（归一化，左下原点）
    var opacity: CGFloat = 0.78               // 遮挡不透明度
    var blockRect = CGRect(x: 0.25, y: 0.3, width: 0.5, height: 0.4)  // 遮挡区域（归一化）
    var rate: CGFloat = 2.0                   // 速度倍率

    // 画面标注（kind == .draw）
    var shape: VShape = .arrow
    var p1 = CGPoint(x: 0.24, y: 0.62)        // 起点（归一化，左下原点）
    var p2 = CGPoint(x: 0.58, y: 0.40)        // 终点
    var stroke = NSColor(srgbRed: 1.0, green: 0.23, blue: 0.19, alpha: 1)
    var strokeWidth: CGFloat = 0.008          // 线宽 = 画面高度 × 这个值
    var dashed = false                        // 实线 / 虚线
    var head = 0                              // 箭头朝向：0 右 1 左 2 双 3 无

    var end: Double { start + duration }

    /// 线宽按 1080p 折算成像素，给界面显示用
    var strokePx: CGFloat {
        get { (strokeWidth * 1080).rounded() }
        set { strokeWidth = max(2, min(120, newValue)) / 1080 }
    }
}

// MARK: - 图层轨道

final class LayerTrackView: NSView {
    var duration: Double = 0 { didSet { needsDisplay = true } }
    var layers: [VLayer] = [] { didSet { needsDisplay = true } }
    var selected: Int? { didSet { needsDisplay = true } }
    var playhead: Double = 0 { didSet { needsDisplay = true } }

    var onSelect: ((Int) -> Void)?
    var onChange: ((Int, Double, Double) -> Void)?

    private enum Drag { case none, move(index: Int, grabOffset: Double), tail(Int), head(Int) }
    private var drag: Drag = .none

    override var isFlipped: Bool { true }

    private var laneH: CGFloat { max(8, (bounds.height - 4) / CGFloat(max(1, VLayer.Kind.allCases.count))) }

    private func x(for t: Double) -> CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(max(0, min(1, t / duration))) * bounds.width
    }

    private func time(at px: CGFloat) -> Double {
        guard bounds.width > 1 else { return 0 }
        return Double(max(0, min(1, px / bounds.width))) * duration
    }

    private func laneY(_ kind: VLayer.Kind) -> CGFloat {
        CGFloat(kind.rawValue) * laneH + 2
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 1.0, alpha: 0.05).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        // 5 条泳道底色
        for k in VLayer.Kind.allCases {
            NSColor(white: 1.0, alpha: 0.03).setFill()
            NSRect(x: 1, y: laneY(k), width: bounds.width - 2, height: laneH - 2).fill()
        }
        guard duration > 0 else { return }
        for (i, l) in layers.enumerated() {
            let r = NSRect(x: x(for: l.start), y: laneY(l.kind),
                           width: max(6, x(for: l.end) - x(for: l.start)), height: laneH - 2)
            let c = l.kind.color
            (selected == i ? c : c.withAlphaComponent(0.75)).setFill()
            let p = NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3)
            p.fill()
            if selected == i {
                NSColor.white.setStroke()
                p.lineWidth = 1.5
                p.stroke()
                NSColor.white.withAlphaComponent(0.9).setFill()
                NSRect(x: r.maxX - 2, y: r.minY + 1, width: 2, height: r.height - 2).fill()
            }
            // 文字标签
            if r.width > 42 {
                let text = l.kind == .text ? l.text : l.kind.title
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 8.5, weight: .semibold),
                    .foregroundColor: NSColor(white: 0.08, alpha: 0.9)
                ]
                let clipped = NSRect(x: r.minX + 4, y: r.minY + 1, width: r.width - 8, height: r.height - 2)
                (text as NSString).draw(in: clipped, withAttributes: attrs)
            }
        }
        // 播放头
        let px = x(for: playhead)
        NSColor.white.withAlphaComponent(0.9).setFill()
        NSRect(x: px - 0.75, y: 0, width: 1.5, height: bounds.height).fill()
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard duration > 0 else { return }
        // 从后往前命中，后加的画在上层
        for i in layers.indices.reversed() {
            let l = layers[i]
            let r = NSRect(x: x(for: l.start), y: laneY(l.kind),
                           width: max(6, x(for: l.end) - x(for: l.start)), height: laneH - 2)
            guard r.contains(p) else { continue }
            onSelect?(i)
            if abs(p.x - r.maxX) < 5 {
                drag = .tail(i)
            } else if abs(p.x - r.minX) < 5 {
                drag = .head(i)
            } else {
                drag = .move(index: i, grabOffset: time(at: p.x) - l.start)
            }
            return
        }
        // 点空白：不动
        drag = .none
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let t = time(at: p.x)
        switch drag {
        case .none:
            return
        case let .move(i, offset):
            guard i < layers.count else { return }
            let minDur = 0.2
            var s = t - offset
            s = max(0, min(duration - minDur, s))
            let d = min(layers[i].duration, duration - s)
            layers[i].start = s
            layers[i].duration = max(minDur, d)
            onChange?(i, s, layers[i].duration)
        case let .tail(i):
            guard i < layers.count else { return }
            let s = layers[i].start
            var e = max(s + 0.2, min(duration, t))
            e = min(e, duration)
            layers[i].duration = e - s
            onChange?(i, s, layers[i].duration)
        case let .head(i):
            guard i < layers.count else { return }
            let e = layers[i].end
            var s = min(max(0, t), e - 0.2)
            s = max(0, s)
            layers[i].start = s
            layers[i].duration = e - s
            onChange?(i, s, layers[i].duration)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { drag = .none }
}

// MARK: - 预览覆盖层（文字 / 遮挡 / 缩放提示）

final class LayerOverlayView: NSView {
    var layers: [VLayer] = [] { didSet { needsDisplay = true } }
    var currentTime: Double = 0 { didSet { needsDisplay = true } }
    var videoSize = CGSize(width: 16, height: 9) { didSet { needsDisplay = true } }
    /// 正在拖出来的一笔（还没提交）
    var draft: VLayer? { didSet { needsDisplay = true } }
    /// 当前选中的标注（画个虚线框提示能拖）
    var selectedDraw: Int? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func videoRect() -> NSRect {
        guard videoSize.width > 1, videoSize.height > 1 else { return bounds }
        let s = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let w = videoSize.width * s, h = videoSize.height * s
        return NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !layers.isEmpty else { return }
        let vr = videoRect()
        for l in layers where l.start <= currentTime && currentTime <= l.end {
            switch l.kind {
            case .blur:
                let r = NSRect(x: vr.minX + l.blockRect.minX * vr.width,
                               y: vr.minY + (1 - l.blockRect.maxY) * vr.height,
                               width: l.blockRect.width * vr.width,
                               height: l.blockRect.height * vr.height)
                NSColor(white: 0.05, alpha: l.opacity).setFill()
                NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
            case .text:
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: l.fontSize, weight: .semibold),
                    .foregroundColor: NSColor.white
                ]
                let size = (l.text as NSString).size(withAttributes: attrs)
                let cx = vr.minX + l.textPos.x * vr.width
                let cy = vr.minY + (1 - l.textPos.y) * vr.height
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
                shadow.shadowBlurRadius = 4
                shadow.shadowOffset = NSSize(width: 0, height: -1)
                var a = attrs
                a[.shadow] = shadow
                (l.text as NSString).draw(at: NSPoint(x: cx - size.width / 2, y: cy - size.height / 2),
                                          withAttributes: a)
            case .draw:
                VDraw.draw(l, in: vr, flipY: true)
            default:
                break
            }
        }
        if let d = draft, d.kind == .draw {
            VDraw.draw(d, in: vr, flipY: true)
        }
        if let sel = selectedDraw, sel < layers.count, layers[sel].kind == .draw {
            let b = VDraw.bounds(layers[sel])
            let r = NSRect(x: vr.minX + b.minX * vr.width,
                           y: vr.minY + (1 - b.maxY) * vr.height,
                           width: b.width * vr.width, height: b.height * vr.height)
            let box = NSBezierPath(rect: r)
            box.lineWidth = 1
            let dash: [CGFloat] = [4, 3]
            box.setLineDash(dash, count: dash.count, phase: 0)
            NSColor.white.withAlphaComponent(0.85).setStroke()
            box.stroke()
            NSColor(srgbRed: 0.04, green: 0.52, blue: 1, alpha: 1).setFill()
            for p in [NSPoint(x: r.minX, y: r.minY), NSPoint(x: r.maxX, y: r.minY),
                      NSPoint(x: r.minX, y: r.maxY), NSPoint(x: r.maxX, y: r.maxY)] {
                NSRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6).fill()
            }
        }
    }
}

// MARK: - 合成（导出用真正烧进画面）

enum VEComposition {

    struct Result {
        let composition: AVMutableComposition
        let videoComposition: AVMutableVideoComposition
        let duration: CMTime
        let renderSize: CGSize
    }

    /// 裁剪 + 速度/冻结铺成时间轴，缩放/文字/遮挡用 Core Image 逐帧烧进画面
    static func build(asset: AVAsset, trimStart: Double, trimEnd: Double,
                      layers: [VLayer]) -> Result? {
        guard let vTrack = asset.tracks(withMediaType: .video).first else { return nil }
        let pref = vTrack.preferredTransform
        let natural = vTrack.naturalSize
        let size = CGSize(width: abs(natural.applying(pref).width),
                          height: abs(natural.applying(pref).height))

        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video,
                                            preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        let srcAudio = asset.tracks(withMediaType: .audio).first
        let ca: AVMutableCompositionTrack? = srcAudio == nil ? nil
            : comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        let timescale: CMTimeScale = 600
        var outSec: Double = 0
        struct Mapping { var srcStart: Double; var srcEnd: Double; var outStart: Double; var outEnd: Double }
        var maps: [Mapping] = []

        func insert(_ from: Double, _ to: Double, rate: Double) {
            let dur = to - from
            guard dur > 0.004 else { return }
            let range = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: timescale),
                                    duration: CMTime(seconds: dur, preferredTimescale: timescale))
            insertSilently { try cv.insertTimeRange(range, of: vTrack,
                                                    at: CMTime(seconds: outSec, preferredTimescale: timescale)) }
            if let ca, let srcAudio {
                insertSilently { try ca.insertTimeRange(range, of: srcAudio,
                                                        at: CMTime(seconds: outSec, preferredTimescale: timescale)) }
            }
            var outDur = dur / rate
            if abs(rate - 1) > 0.001 {
                let r = CMTimeRange(start: CMTime(seconds: outSec, preferredTimescale: timescale),
                                    duration: CMTime(seconds: dur, preferredTimescale: timescale))
                cv.scaleTimeRange(r, toDuration: CMTime(seconds: outDur, preferredTimescale: timescale))
                if let ca {
                    ca.scaleTimeRange(r, toDuration: CMTime(seconds: outDur, preferredTimescale: timescale))
                }
            }
            outDur = max(0.004, outDur)
            maps.append(Mapping(srcStart: from, srcEnd: to, outStart: outSec, outEnd: outSec + outDur))
            outSec += outDur
        }

        func freeze(at t: Double, duration: Double) {
            guard duration > 0.05 else { return }
            let tick = 1.0 / 30.0
            let range = CMTimeRange(start: CMTime(seconds: t, preferredTimescale: timescale),
                                    duration: CMTime(seconds: tick, preferredTimescale: timescale))
            insertSilently { try cv.insertTimeRange(range, of: vTrack,
                                                    at: CMTime(seconds: outSec, preferredTimescale: timescale)) }
            let r = CMTimeRange(start: CMTime(seconds: outSec, preferredTimescale: timescale),
                                duration: CMTime(seconds: tick, preferredTimescale: timescale))
            cv.scaleTimeRange(r, toDuration: CMTime(seconds: duration, preferredTimescale: timescale))
            maps.append(Mapping(srcStart: t, srcEnd: t + tick, outStart: outSec, outEnd: outSec + duration))
            outSec += duration
        }

        let events = layers.filter { $0.kind == .speed || $0.kind == .freeze }
            .sorted { $0.start < $1.start }
        var cursor = trimStart
        for e in events {
            let s = max(trimStart, min(trimEnd, e.start))
            if s > cursor + 0.004 { insert(cursor, s, rate: 1) }
            if e.kind == .speed {
                let to = max(s, min(trimEnd, e.start + e.duration))
                insert(s, to, rate: Double(max(0.1, e.rate)))
                cursor = to
            } else {
                freeze(at: s, duration: e.duration)
                cursor = s
            }
        }
        if trimEnd > cursor + 0.004 { insert(cursor, trimEnd, rate: 1) }

        let total = max(0.12, outSec)

        func mapTime(_ t: Double) -> Double {
            for m in maps where t >= m.srcStart - 0.001 && t <= m.srcEnd + 0.001 {
                let p = (t - m.srcStart) / max(0.0001, m.srcEnd - m.srcStart)
                return m.outStart + p * (m.outEnd - m.outStart)
            }
            return min(outSec, max(0, t - trimStart))
        }

        // 叠加层预渲染（文字位图）
        struct Overlay {
            var a: Double
            var b: Double
            var image: CIImage?     // 文字
            var blur: CGRect?       // 遮挡区域（像素，左下原点）
            var opacity: CGFloat
        }
        var overlays: [Overlay] = []
        for l in layers where l.kind == .text || l.kind == .blur || l.kind == .draw {
            let a = mapTime(l.start), b = mapTime(l.end)
            if l.kind == .blur {
                let r = CGRect(x: l.blockRect.minX * size.width,
                               y: l.blockRect.minY * size.height,
                               width: l.blockRect.width * size.width,
                               height: l.blockRect.height * size.height)
                overlays.append(Overlay(a: a, b: b, image: nil, blur: r, opacity: l.opacity))
            } else if l.kind == .draw {
                if let img = VDraw.image(l, canvas: size) {
                    overlays.append(Overlay(a: a, b: b, image: img, blur: nil, opacity: 1))
                }
            } else if let img = textImage(l, canvas: size) {
                overlays.append(Overlay(a: a, b: b, image: img, blur: nil, opacity: 1))
            }
        }

        // 缩放
        let zooms = layers.filter { $0.kind == .zoom }.sorted { $0.start < $1.start }
            .map { (a: mapTime($0.start), b: mapTime($0.end), scale: $0.scale, focus: $0.focus) }

        let renderRect = CGRect(origin: .zero, size: size)
        let vc = AVMutableVideoComposition(asset: comp, applyingCIFiltersWithHandler: { request in
            var img = request.sourceImage.cropped(to: renderRect)
            let t = CMTimeGetSeconds(request.compositionTime)

            // 缩放（0.25s 缓动）
            if let z = zooms.first(where: { t >= $0.a && t <= $0.b }) {
                let fade = min(0.25, max(0.05, (z.b - z.a) / 3))
                var k: CGFloat = 1
                if t < z.a + fade { k = CGFloat((t - z.a) / fade) }
                else if t > z.b - fade { k = CGFloat((z.b - t) / fade) }
                k = max(0, min(1, k))
                let s = 1 + (max(1, z.scale) - 1) * k
                if s > 1.001 {
                    let px = z.focus.x * size.width, py = z.focus.y * size.height
                    let tx = px - px * s, ty = py - py * s
                    let zoomed = img.transformed(by: CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: tx, ty: ty))
                    img = zoomed.cropped(to: renderRect)
                }
            }

            // 遮挡 / 文字
            for o in overlays where t >= o.a && t <= o.b {
                if let r = o.blur {
                    let blurred = img.clampedToExtent()
                        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 24])
                        .cropped(to: r)
                    img = blurred.applyingFilter("CIColorMatrix", parameters: [
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: o.opacity)
                    ]).composited(over: img)
                } else if let text = o.image {
                    img = text.composited(over: img)
                }
            }

            request.finish(with: img.cropped(to: renderRect), context: nil)
        })
        vc.renderSize = size
        vc.frameDuration = CMTime(value: 1, timescale: 30)

        return Result(composition: comp, videoComposition: vc,
                      duration: CMTime(seconds: total, preferredTimescale: timescale), renderSize: size)
    }

    /// 把文字画成位图（2 倍分辨率，导出时缩放贴到画面上）
    private static func textImage(_ l: VLayer, canvas: CGSize) -> CIImage? {
        let k: CGFloat = 2
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: l.fontSize * k, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let text = l.text.isEmpty ? "文字" : l.text
        let bounds = (text as NSString).size(withAttributes: attrs)
        let w = Int(ceil(bounds.width)) + 8, h = Int(ceil(bounds.height)) + 8
        guard w > 0, h > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            (text as NSString).draw(at: NSPoint(x: 4, y: 4), withAttributes: attrs)
            ctx.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = rep.cgImage else { return nil }
        var img = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k))
        let x = l.textPos.x * canvas.width - img.extent.width / 2
        let y = l.textPos.y * canvas.height - img.extent.height / 2
        img = img.transformed(by: CGAffineTransform(translationX: x, y: y))
        return img
    }

    private static func insertSilently(_ body: () throws -> Void) {
        do { try body() } catch { Log.write("合成插入片段失败：\(error.localizedDescription)") }
    }
}
