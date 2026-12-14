import AppKit

final class OverlayWindow: NSWindow {
    weak var owner: CaptureController?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func close() {
        super.close()
        owner?.overlayClosed(self)
    }
}

final class OverlayView: NSView {

    enum Mode { case selecting, editing }

    struct ToolbarItem {
        enum Kind {
            case tool(Tool)
            case color(Int)
            case undo, copy, save, pin, close
        }
        var kind: Kind
        var rect: NSRect
    }

    let shot: ScreenShot
    unowned let controller: CaptureController

    var mode: Mode = .selecting
    private var startPoint: NSPoint?
    private var dragPoint: NSPoint = .zero
    private(set) var selRect: NSRect = .zero

    var autoCopyOnRelease = false
    var tool: Tool = .rect
    var colorIndex = 0
    var lineWidth: CGFloat = 3
    private var annotations: [Annotation] = []
    private var drafting: Annotation?
    private var toolbarItems: [ToolbarItem] = []
    private var hoveredItem: Int? = nil
    private var trackingArea: NSTrackingArea?
    private var textField: NSTextField?
    private var textAnchor: NSPoint = .zero

    private var hintText: String {
        autoCopyOnRelease
            ? "松开鼠标即复制到剪贴板  ·  双击全屏  ·  Esc 退出"
            : "拖动框选  ·  双击全屏  ·  Esc 退出"
    }

    init(shot: ScreenShot, controller: CaptureController) {
        self.shot = shot
        self.controller = controller
        super.init(frame: NSRect(origin: .zero, size: shot.screen.frame.size))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    // MARK: - 演示

    func demoHover(at p: NSPoint) {
        dragPoint = p
        startPoint = nil
        needsDisplay = true
    }

    func startDemo(rect: NSRect) {
        selRect = rect
        dragPoint = NSPoint(x: rect.midX, y: rect.midY)
        mode = .editing
        var a = Annotation(kind: .rect, start: NSPoint(x: rect.minX + 40, y: rect.minY + 40),
                           end: NSPoint(x: rect.minX + 220, y: rect.minY + 160))
        a.color = .systemRed
        a.width = 3
        annotations.append(a)
        var b = Annotation(kind: .arrow, start: NSPoint(x: rect.minX + 260, y: rect.minY + 200),
                           end: NSPoint(x: rect.minX + 420, y: rect.minY + 90))
        b.color = .systemBlue
        b.width = 3
        annotations.append(b)
        var t = Annotation(kind: .text, start: NSPoint(x: rect.minX + 40, y: rect.minY + 230), end: .zero)
        t.text = "文字标注"
        t.color = .systemYellow
        t.width = 3
        annotations.append(t)
        layoutToolbar()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    // MARK: - 事件

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dragPoint = p
        if ProcessInfo.processInfo.environment["SNIPLITE_DEBUG"] != nil {
            FileHandle.standardError.write("win=\(event.locationInWindow) view=\(p) bounds=\(bounds) screen=\(String(describing: window?.frame)) scale=\(shot.scale)\n".data(using: .utf8)!)
        }
        if mode == .selecting { needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dragPoint = p

        if mode == .editing {
            if event.clickCount == 2, selRect.insetBy(dx: -2, dy: -2).contains(p), hitToolbar(p) == nil {
                commitCopy()
                return
            }
            if let index = hitToolbar(p) {
                hoveredItem = index
                needsDisplay = true
                return
            }
            if selRect.contains(p) {
                if tool == .text { beginTextInput(at: p); return }
                if !annotations.isEmpty, event.modifierFlags.contains(.command) { return }
                drafting = Annotation(kind: tool, start: p, end: p,
                                      points: [p], text: "",
                                      color: Palette.colors[colorIndex], width: lineWidth)
                needsDisplay = true
                return
            }
            // 点在选区外：重新框选
            mode = .selecting
            annotations.removeAll()
            selRect = .zero
            startPoint = p
            needsDisplay = true
            return
        }

        if event.clickCount == 2 {
            selRect = bounds
            dragPoint = p
            if autoCopyOnRelease { copyNow() } else { enterEditing() }
            return
        }
        startPoint = p
        selRect = .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dragPoint = p
        if mode == .selecting, let s = startPoint {
            selRect = AnnotationRenderer.normalized(s, p)
            needsDisplay = true
            return
        }
        if var d = drafting {
            d.end = p
            if d.kind == .pen { d.points.append(p) }
            drafting = d
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)

        if mode == .editing {
            if let index = hoveredItem {
                hoveredItem = nil
                perform(action: toolbarItems[index].kind)
                needsDisplay = true
                return
            }
            if var d = drafting {
                d.end = p
                drafting = nil
                let r = AnnotationRenderer.normalized(d.start, d.end)
                let valid = d.kind == .pen ? d.points.count > 2 : (r.width > 3 || r.height > 3)
                if valid {
                    annotations.append(d)
                } else if d.kind == .mosaic, r.width > 1 {
                    annotations.append(d)
                }
                needsDisplay = true
            }
            return
        }

        if selRect.width > 3, selRect.height > 3 {
            if autoCopyOnRelease {
                copyNow()
            } else {
                enterEditing()
            }
        } else {
            selRect = .zero
            startPoint = nil
            needsDisplay = true
        }
    }

    private func enterEditing() {
        mode = .editing
        layoutToolbar()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleKey(event)
    }

    override func keyDown(with event: NSEvent) {
        if handleKey(event) { return }
        super.keyDown(with: event)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 { // Esc
            if textField != nil { finishTextInput(commit: false) }
            else { controller.cancel() }
            return true
        }
        if mode == .selecting {
            if event.keyCode == 36 || event.keyCode == 76 { // Enter
                selRect = bounds
                enterEditing()
                return true
            }
            return false
        }
        if event.keyCode == 36 || event.keyCode == 76 { commitCopy(); return true }
        if mods.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": commitCopy(); return true
            case "s": commitSave(); return true
            case "t", "p": commitPin(); return true
            case "z": undo(); return true
            default: break
            }
        }
        if let ch = event.charactersIgnoringModifiers,
           let n = Int(ch), n >= 1, n <= Tool.allCases.count {
            tool = Tool(rawValue: n - 1)!
            needsDisplay = true
            return true
        }
        return false
    }

    private func undo() {
        if !annotations.isEmpty { annotations.removeLast() }
        needsDisplay = true
    }

    // MARK: - 工具栏

    private func layoutToolbar() {
        toolbarItems.removeAll()
        let h: CGFloat = 40
        let btn: CGFloat = 30
        let gap: CGFloat = 4
        var order: [ToolbarItem.Kind] = Tool.allCases.map { .tool($0) }
        order.append(.undo)
        order.append(.copy)
        order.append(.save)
        order.append(.pin)
        order.append(.close)
        let colorCount = Palette.colors.count

        var width: CGFloat = 10
        for k in order {
            width += btn + gap
            if case .tool = k {} 
        }
        width += CGFloat(colorCount) * 20 + 8 + 10

        let y: CGFloat
        if selRect.maxY + h + 14 < bounds.height {
            y = selRect.maxY + 12
        } else {
            y = max(8, selRect.minY - h - 12)
        }
        var x = min(max(8, selRect.midX - width / 2), bounds.width - width - 8)

        let bg = NSRect(x: x, y: y, width: width, height: h)
        var cursor = x + 10
        for k in order {
            toolbarItems.append(ToolbarItem(kind: k,
                                            rect: NSRect(x: cursor, y: y + (h - btn) / 2, width: btn, height: btn)))
            cursor += btn + gap
        }
        cursor += 4
        let dot: CGFloat = 18
        for i in 0..<colorCount {
            toolbarItems.append(ToolbarItem(kind: .color(i),
                                            rect: NSRect(x: cursor, y: y + (h - dot) / 2, width: dot, height: dot)))
            cursor += 20
        }
        toolbarRect = bg
        needsDisplay = true
    }

    private(set) var toolbarRect: NSRect = .zero

    private func hitToolbar(_ p: NSPoint) -> Int? {
        guard mode == .editing, toolbarRect.contains(p) else { return nil }
        return toolbarItems.firstIndex { $0.rect.contains(p) }
    }

    private func perform(action: ToolbarItem.Kind) {
        switch action {
        case .tool(let t): tool = t
        case .color(let i): colorIndex = i
        case .undo: undo()
        case .copy: commitCopy()
        case .save: commitSave()
        case .pin: commitPin()
        case .close: controller.cancel()
        }
    }

    // MARK: - 文字

    private func beginTextInput(at p: NSPoint) {
        finishTextInput(commit: true)
        textAnchor = p
        let f = NSTextField(frame: NSRect(x: p.x, y: p.y - 14, width: 220, height: 26))
        f.font = .systemFont(ofSize: 18, weight: .semibold)
        f.textColor = Palette.colors[colorIndex]
        f.backgroundColor = NSColor.black.withAlphaComponent(0.35)
        f.isBordered = false
        f.focusRingType = .none
        f.placeholderString = "输入文字后回车"
        f.target = self
        f.action = #selector(commitTextAction)
        addSubview(f)
        textField = f
        window?.makeFirstResponder(f)
        needsDisplay = true
    }

    @objc private func commitTextAction() {
        finishTextInput(commit: true)
        window?.makeFirstResponder(self)
    }

    private func finishTextInput(commit: Bool) {
        guard let f = textField else { return }
        let text = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        f.removeFromSuperview()
        textField = nil
        if commit, !text.isEmpty {
            var a = Annotation(kind: .text, start: textAnchor, end: textAnchor)
            a.text = text
            a.color = Palette.colors[colorIndex]
            a.width = max(2, lineWidth)
            annotations.append(a)
        }
        needsDisplay = true
    }

    // MARK: - 导出

    func debugSelect(_ r: NSRect) {
        selRect = r
        mode = .editing
        needsDisplay = true
    }

    func debugAnnotate() {
        var a = Annotation(kind: .arrow, start: NSPoint(x: selRect.minX + 40, y: selRect.minY + 40),
                           end: NSPoint(x: selRect.minX + 240, y: selRect.minY + 160))
        a.color = .systemRed
        a.width = 4
        annotations.append(a)
        var t = Annotation(kind: .text, start: NSPoint(x: selRect.minX + 40, y: selRect.minY + 200), end: .zero)
        t.text = "方向测试 ABC"
        t.color = .systemBlue
        t.width = 3
        annotations.append(t)
        var m = Annotation(kind: .mosaic, start: NSPoint(x: selRect.minX + 300, y: selRect.minY + 240),
                           end: NSPoint(x: selRect.minX + 460, y: selRect.minY + 340))
        m.color = .black
        m.width = 3
        annotations.append(m)
    }

    /// 调试：走真正的"贴图"路径，用来核对贴图窗口位置
    func debugPin() {
        commitPin()
    }

    func renderResult() -> NSImage? {
        finishTextInput(commit: true)
        let r = selRect.intersection(bounds)
        guard r.width > 1, r.height > 1 else { return nil }
        let s = shot.scale
        let pw = max(1, Int((r.width * s).rounded()))
        let ph = max(1, Int((r.height * s).rounded()))
        guard let ctx = CGContext(data: nil, width: pw, height: ph,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        // CGContext 是左下原点；这里把 CTM 真正翻成"选区左上角为原点、y 向下"，
        // 才能和 selRect / 标注用的 flipped 坐标一致
        // （NSGraphicsContext(flipped:) 只改标志位，并不会改 CTM）
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: 0, y: r.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -r.minX, y: -r.minY)
        ImageDraw.upright(shot.cg, in: bounds)
        AnnotationRenderer.draw(annotations, mosaicSource: shot.pixelated, imageFrame: bounds)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: r.width, height: r.height))
    }

    private func copyNow() {
        guard let img = renderResult() else { controller.cancel(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([img])
        History.add(img)
        controller.finish(message: nil)
    }

    private func commitCopy() {
        guard let img = renderResult() else { controller.cancel(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([img])
        History.add(img)
        controller.finish(message: "已复制到剪贴板")
    }

    private func commitSave() {
        guard let img = renderResult() else { controller.cancel(); return }
        History.add(img)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "SnipSpot-\(fmt.string(from: Date())).png"
        panel.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        controller.hideOverlaysForPanel()
        panel.begin { resp in
            if resp == .OK, let url = panel.url,
               let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let rep = NSBitmapImageRep(cgImage: cg)
                let data = rep.representation(using: .png, properties: [:])
                if let data { try? data.write(to: url) }
            }
            self.controller.finish(message: nil)
        }
    }

    private func commitPin() {
        guard let img = renderResult() else { controller.cancel(); return }
        History.add(img)
        // selRect 是"窗口内 flipped 坐标"（左上为原点、y 向下），
        // 贴图窗口用的是屏幕全局坐标（左下原点），必须换算，否则贴图会跑到别处。
        let r = selRect.intersection(bounds)
        let frame = shot.screen.frame
        let origin = NSPoint(x: frame.minX + r.minX, y: frame.maxY - r.maxY)
        controller.finish(message: nil)
        PinManager.pin(image: img, at: origin, screen: shot.screen)
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current else { return }
        ctx.imageInterpolation = .high
        ImageDraw.upright(shot.cg, in: bounds)

        // 遮罩：选区外压暗
        let mask = NSBezierPath(rect: bounds)
        if selRect.width > 0 {
            mask.append(NSBezierPath(rect: selRect).reversed)
        }
        NSColor.black.withAlphaComponent(0.45).setFill()
        mask.windingRule = .evenOdd
        mask.fill()

        if mode == .editing {
            ctx.saveGraphicsState()
            NSBezierPath(rect: selRect).addClip()
            AnnotationRenderer.draw(annotations, mosaicSource: shot.pixelated, imageFrame: bounds)
            if let d = drafting {
                AnnotationRenderer.draw([d], mosaicSource: shot.pixelated, imageFrame: bounds)
            }
            ctx.restoreGraphicsState()
            drawSelectionFrame()
            drawToolbar()
            return
        }

        drawSelectionFrame()

        if let s = startPoint {
            let r = AnnotationRenderer.normalized(s, dragPoint)
            drawSizeLabel(r)
        } else {
            drawHint()
        }
        drawMagnifier()
    }

    private func drawSelectionFrame() {
        guard selRect.width > 0 else { return }
        let path = NSBezierPath(rect: selRect)
        path.lineWidth = 1
        NSColor.white.withAlphaComponent(0.95).setStroke()
        path.stroke()

        // 四角把手
        let corners: [NSPoint] = [NSPoint(x: selRect.minX, y: selRect.minY),
                                  NSPoint(x: selRect.maxX, y: selRect.minY),
                                  NSPoint(x: selRect.minX, y: selRect.maxY),
                                  NSPoint(x: selRect.maxX, y: selRect.maxY)]
        NSColor.white.setFill()
        for c in corners {
            NSRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5).fill()
        }
        if mode == .editing { drawSizeLabel(selRect) }
    }

    private func drawSizeLabel(_ r: NSRect) {
        let w = Int(r.width * shot.scale)
        let h = Int(r.height * shot.scale)
        let text = "\(w) × \(h)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        var origin = NSPoint(x: r.minX, y: r.minY - size.height - 8)
        if origin.y < 2 { origin.y = r.minY + 6 }
        let bg = NSRect(x: origin.x, y: origin.y, width: size.width + 12, height: size.height + 5)
        NSColor(srgbRed: 0.1, green: 0.11, blue: 0.13, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(at: NSPoint(x: origin.x + 6, y: origin.y + 2.5), withAttributes: attrs)
    }

    private func drawHint() {
        guard Settings.hintsEnabled else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (hintText as NSString).size(withAttributes: attrs)
        let bg = NSRect(x: (bounds.width - size.width) / 2 - 14,
                        y: 60, width: size.width + 28, height: size.height + 14)
        NSColor(srgbRed: 0.1, green: 0.11, blue: 0.13, alpha: 0.82).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 8, yRadius: 8).fill()
        (hintText as NSString).draw(at: NSPoint(x: bg.minX + 14, y: bg.minY + 7), withAttributes: attrs)
    }

    private func drawMagnifier() {
        if ProcessInfo.processInfo.environment["NO_MAG"] != nil { return }
        let p = dragPoint
        guard bounds.contains(p) else { return }
        let side: CGFloat = 132
        let zoom: CGFloat = 8
        var origin = NSPoint(x: p.x + 22, y: p.y + 22)
        if origin.x + side > bounds.width { origin.x = p.x - side - 22 }
        if origin.y + side > bounds.height { origin.y = p.y - side - 22 }
        origin.x = max(8, origin.x)
        origin.y = max(8, origin.y)
        let frame = NSRect(x: origin.x, y: origin.y, width: side, height: side)

        // 从原图裁一块放大
        let centerPX = Int(p.x * shot.scale)
        let centerPY = Int(p.y * shot.scale)
        let cropSide = Int((side / zoom) * shot.scale)
        let cropRect = CGRect(x: centerPX - cropSide / 2, y: centerPY - cropSide / 2,
                              width: cropSide, height: cropSide).integral
        if let crop = shot.cg.cropping(to: cropRect) {
            NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6).addClip()
            ImageDraw.upright(crop, in: frame, interpolation: .none)
        }

        // 边框
        let border = NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6)
        border.lineWidth = 1.5
        NSColor.white.withAlphaComponent(0.85).setStroke()
        border.stroke()

        // 中心十字与取样方框
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let h = NSBezierPath()
        h.move(to: NSPoint(x: frame.midX - 8, y: frame.midY))
        h.line(to: NSPoint(x: frame.midX + 8, y: frame.midY))
        h.move(to: NSPoint(x: frame.midX, y: frame.midY - 8))
        h.line(to: NSPoint(x: frame.midX, y: frame.midY + 8))
        h.lineWidth = 1
        h.stroke()
        let px = NSRect(x: frame.midX - 4, y: frame.midY - 4, width: 8, height: 8)
        let pxPath = NSBezierPath(rect: px)
        pxPath.lineWidth = 1
        NSColor.systemRed.setStroke()
        pxPath.stroke()

        // 底部信息条：坐标 / 颜色
        var info = "x \(Int(p.x))  y \(Int(p.y))"
        var hex = ""
        if let c = shot.sampler?.color(atPixel: centerPX, centerPY)?.usingColorSpace(.sRGB) {
            hex = String(format: "#%02X%02X%02X",
                         Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
        }
        if !hex.isEmpty { info += "   \(hex)" }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let sz = (info as NSString).size(withAttributes: attrs)
        let bg = NSRect(x: frame.minX, y: frame.maxY + 4, width: max(frame.width, sz.width + 12), height: sz.height + 6)
        NSColor(srgbRed: 0.1, green: 0.11, blue: 0.13, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 4, yRadius: 4).fill()
        (info as NSString).draw(at: NSPoint(x: bg.minX + 6, y: bg.minY + 3), withAttributes: attrs)
    }

    private func drawToolbar() {
        guard toolbarRect != .zero else { return }
        let bg = NSBezierPath(roundedRect: toolbarRect, xRadius: 9, yRadius: 9)
        NSColor(srgbRed: 0.13, green: 0.14, blue: 0.16, alpha: 0.95).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.12).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        for (index, item) in toolbarItems.enumerated() {
            switch item.kind {
            case .tool(let t):
                let active = (t == tool)
                let r = item.rect.insetBy(dx: 3, dy: 3)
                if active {
                    NSColor.systemBlue.withAlphaComponent(0.9).setFill()
                    NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
                } else if hoveredItem == index {
                    NSColor.white.withAlphaComponent(0.12).setFill()
                    NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill()
                }
                drawSymbol(t.symbol, in: item.rect,
                           color: active ? .white : NSColor.white.withAlphaComponent(0.82))
            case .color(let i):
                let c = Palette.colors[i]
                let r = item.rect.insetBy(dx: 1, dy: 1)
                let path = NSBezierPath(ovalIn: r)
                c.setFill()
                path.fill()
                if i == colorIndex {
                    NSColor.systemBlue.setStroke()
                    let ring = NSBezierPath(ovalIn: r.insetBy(dx: -3, dy: -3))
                    ring.lineWidth = 2
                    ring.stroke()
                }
            case .undo:
                drawSymbol("arrow.uturn.backward", in: item.rect, color: .white)
            case .copy:
                drawSymbol("doc.on.doc", in: item.rect, color: .white)
            case .save:
                drawSymbol("square.and.arrow.down", in: item.rect, color: .white)
            case .pin:
                drawSymbol("pin", in: item.rect, color: .white)
            case .close:
                drawSymbol("xmark", in: item.rect, color: NSColor.systemRed)
            }
        }
    }

    private func drawSymbol(_ name: String, in rect: NSRect, color: NSColor) {
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) else { return }
        let size = img.size
        let r = NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                       width: size.width, height: size.height)
        ImageDraw.upright(img, in: r)
    }
}