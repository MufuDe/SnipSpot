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
    var ocrOnRelease = false
    var scrollOnRelease = false
    var tool: Tool = .rect
    var colorIndex = 0
    /// 线宽（矩形 / 椭圆 / 箭头 / 画笔）
    var lineWidth: CGFloat = 3
    /// 马赛克颗粒（每个块的边长，pt）
    private var mosaicWidth: CGFloat = 14
    private var highlightWidth: CGFloat = 18
    /// 实线 / 虚线
    private var lineStyle: LineStyle = .solid
    /// 箭头方向
    private var arrowHeadStyle: ArrowHead = .end
    /// 文字字号与字体
    private var textFontSize: CGFloat = 18
    private var textFontName: String = ""
    /// 标注参数条
    private var optionsBar: ToolOptionsBar?
    private var annotations: [Annotation] = []
    private var drafting: Annotation?
    private var toolbarItems: [ToolbarItem] = []
    private var hoveredItem: Int? = nil
    private var trackingArea: NSTrackingArea?
    private var textField: NSTextField?
    private var textAnchor: NSPoint = .zero
    // 滚动捕获：框完不动，3 秒后自动开跑
    private var countdownTimer: Timer?
    private var countdownLeft = 0
    /// 滚动捕获进行中：这一层只当遮罩用，不响应任何操作
    private var scrollRunning = false
    /// 用户自己框出来的区域（切到“建议窗口”后 selRect 会变成窗口，这里留底）
    private var ownRect: NSRect = .zero
    /// 还没开始拖之前：光标下自动识别出的“最小规则矩形”，点一下就能选它
    private var hoverRect: NSRect?
    private var hoverPending: NSRect?
    private var hoverPendingStart: NSPoint = .zero
    private var lastHoverQuery: (point: NSPoint, at: Date)?
    /// 松手后自动识别出的、和选区最贴合的窗口
    private var suggestRect: NSRect?
    private var usingSuggestion = false

    // 编辑已有贴图（在贴图上按空格进入）
    weak var editTarget: PinWindow?
    private var pinRect: NSRect = .zero
    private var pinPixelScale: CGFloat = 1
    private var pinSource: CGImage?
    private var pinImage: NSImage?
    private var ratioName = "自由格式"
    private var sizeFields: [NSTextField] = []

    // 四点透视校正
    /// 进来就直接开四点模式（菜单「四点透视校正」）
    var quadRequested = false
    /// 调试用：直接给定四点（视图坐标 x1,y1,…）
    var quadPreset: [NSPoint]?
    private var quadMode = false
    private var quadPoints: [NSPoint] = []
    private var quadDragIndex: Int?
    private var quadMoveFrom: (mouse: NSPoint, points: [NSPoint])?
    private var quadActive = 0
    private var quadOutSize = CGSize(width: 100, height: 100)
    private var quadPreview: NSImage?
    private var quadPreviewDirty = true
    private var quadPreviewAt = Date.distantPast
    private var quadBarRect = NSRect.zero
    private var quadResetRect = NSRect.zero
    private var quadOkRect = NSRect.zero
    private var quadWField: NSTextField?
    private var quadHField: NSTextField?

    // 滚动捕获结果：整张长图缩放到屏幕上做编辑
    private var imageSource: NSImage?
    private var imageCG: CGImage?
    private var imageRect: NSRect = .zero
    private var imageScale: CGFloat = 1

    private var panFrom: (mouse: NSPoint, rect: NSRect)?
    // 缩略图：图放大到超出屏幕时，右侧显示整图 + 当前可视范围
    private var minimapPanel: NSRect = .zero
    private var minimapContent: NSRect = .zero
    private var minimapDragging = false

    /// 当前编辑对象的“像素 / point”比例
    private var pxScale: CGFloat {
        if imageSource != nil { return imageScale }
        return editTarget != nil ? pinPixelScale : shot.scale
    }
    /// 马赛克取样用的**原始**底图（马赛克自己按颗粒大小去像素化，不用预糊好的图）
    private var mosaicSource: NSImage {
        if let f = frozen { return f }
        if let s = imageSource { return s }
        if let p = pinImage { return p }
        return shot.image
    }
    private var sourceFrame: NSRect {
        if frozen != nil { return selRect }
        if imageSource != nil { return imageRect }
        return editTarget != nil ? pinRect : bounds
    }

    /// 打开一张比屏幕长的图（滚动捕获结果）来编辑：等比缩放到屏幕中央
    func configureForImage(_ img: NSImage) {
        imageSource = img
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        imageCG = cg
        let maxW = bounds.width * 0.9
        let maxH = bounds.height * 0.86
        let k = min(maxW / max(1, img.size.width), maxH / max(1, img.size.height), 1)
        let w = max(120, img.size.width * k)
        let h = max(80, img.size.height * k)
        imageRect = NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2,
                           width: w, height: h)
        imageScale = CGFloat(cg.width) / w

        selRect = imageRect
        dragPoint = NSPoint(x: imageRect.midX, y: imageRect.midY)
        mode = .editing
        layoutToolbar()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func configureForPin(_ pin: PinWindow, rect: NSRect) {
        editTarget = pin
        pinRect = rect
        selRect = rect
        if let cg = pin.image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            pinSource = cg
            pinPixelScale = CGFloat(cg.width) / max(1, rect.width)
            pinImage = NSImage(cgImage: cg, size: rect.size)
        }
        mode = .editing
        layoutToolbar()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private var hintText: String {
        if scrollOnRelease {
            guard selRect.width > 3 else { return "拖动框选要滚动截取的区域  ·  Esc 退出" }
            if countdownLeft > 0 {
                return "\(countdownLeft) 秒后自动开始滚动捕获  ·  回车立即开始  ·  拖动可改选区"
            }
            return "回车开始滚动捕获  ·  双击全屏  ·  Esc 退出"
        }
        return ocrOnRelease
            ? "点一下高亮的窗口，或拖动框选要识别的区域  ·  双击全屏  ·  Esc 退出"
            : autoCopyOnRelease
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
        addAnnotation(a)
        var b = Annotation(kind: .arrow, start: NSPoint(x: rect.minX + 260, y: rect.minY + 200),
                           end: NSPoint(x: rect.minX + 420, y: rect.minY + 90))
        b.color = .systemBlue
        b.width = 3
        annotations.append(b)
        var t = Annotation(kind: .text, start: NSPoint(x: rect.minX + 40, y: rect.minY + 230), end: .zero)
        t.text = "文字标注"
        t.color = .systemYellow
        t.width = 3
        addAnnotation(t)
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
        ensureQuadStarted()
        if quadMode {
            dragPoint = p
            updateQuadCursor(at: p)
            needsDisplay = true
            return
        }
        if mode == .selecting { needsDisplay = true }
        updateHiddenCursor(p)
        // 工具栏悬停 → 出中文提示
        if mode == .editing {
            let idx = hitToolbar(p)
            if idx != hoveredItem {
                hoveredItem = idx
                needsDisplay = true
            }
        }
        updateHoverRect(at: p)
        // 松手后：鼠标移进建议的窗口就用窗口，移回自己框的范围就用自己框的
        if mode == .selecting, scrollOnRelease, suggestRect != nil, countdownLeft > 0 {
            if let sug = suggestRect, sug.insetBy(dx: -1, dy: -1).contains(p) {
                if !usingSuggestion {
                    usingSuggestion = true
                    selRect = sug
                    restartCountdown()
                    needsDisplay = true
                }
            } else if ownRect.width > 3, ownRect.insetBy(dx: -1, dy: -1).contains(p) {
                if usingSuggestion {
                    usingSuggestion = false
                    selRect = ownRect
                    restartCountdown()
                    needsDisplay = true
                }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dragPoint = p
        ensureQuadStarted()
        if quadMode {
            quadMouseDown(at: p)
            return
        }
        // 还没开始截：在已有框里按下去就是挪这个框（外面拖才是重新框）
        if mode == .selecting, selRect.width > 4, selRect.height > 4,
           selRect.contains(p), !scrollOnRelease {
            moveBase = (p, selRect)
            NSCursor.closedHand.set()
            return
        }
        // 滚动捕获待开始状态：单击框内就直接开跑（用当前生效的那个框）
        if mode == .selecting, scrollOnRelease, suggestRect != nil, countdownLeft > 0,
           selRect.width > 3, selRect.insetBy(dx: -1, dy: -1).contains(p) {
            startScrollNow()
            return
        }
        // 还没开始拖，光标停在一个识别出来的矩形里：先记着，松手时没拖动就选它
        if mode == .selecting, let h = hoverRect, startPoint == nil,
           h.insetBy(dx: -1, dy: -1).contains(p), event.clickCount == 1 {
            hoverPending = h
            hoverPendingStart = p
            dragPoint = p
            return
        }
        cancelCountdown()

        if mode == .editing {
            if !sizeFields.isEmpty { commitSizeEdit() }
            if minimapVisible {
                layoutMinimap()
                if minimapPanel.contains(p) {
                    if minimapContent.contains(p) {
                        minimapDragging = true
                        minimapJump(to: p)
                    }
                    return
                }
            }
            if imageSource != nil, event.modifierFlags.contains(.shift) {
                panFrom = (p, imageRect)
                return
            }
            // 隐藏操作栏后：进入"纯拖动"状态——不能画标注、不能选工具，
            // 选区里按住就整体挪，边上还是能拉，点选区外面不响应（不毁掉已有标注）
            if toolbarHidden {
                if editTarget == nil, let h = hitResizeHandle(p) {
                    resizeHandle = h
                    resizeBase = selRect
                    return
                }
                if selRect.insetBy(dx: -1, dy: -1).contains(p) {
                    moveBase = (p, selRect)
                    NSCursor.closedHand.set()
                }
                return
            }
            // 四角/四边中点拉伸（贴图编辑时不提供）
            if editTarget == nil, let h = hitResizeHandle(p) {
                resizeHandle = h
                resizeBase = selRect
                return
            }
            // 上方抓手：整体拖动截图区域（贴图编辑时不提供）
            if editTarget == nil, movePillRect(for: selRect).insetBy(dx: -2, dy: -2).contains(p) {
                moveBase = (p, selRect)
                NSCursor.closedHand.set()
                return
            }
            if editTarget == nil, frozen == nil {   // 底图锁住后尺寸也不给改（会把图拉变形）
                let parts = sizeChipParts(for: selRect)
                if parts.button.contains(p) {
                    showRatioMenu(from: parts.button)
                    return
                }
                if parts.wRect.contains(p) || parts.hRect.contains(p) {
                    beginSizeEdit(focusHeight: parts.hRect.contains(p) && !parts.wRect.contains(p))
                    return
                }
                if parts.chip.contains(p) { return }
            }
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
                if tool == .number { placeNumber(at: p); return }
                if !annotations.isEmpty, event.modifierFlags.contains(.command) { return }
                var d = Annotation(kind: tool, start: p, end: p,
                                   points: [p], text: "",
                                   color: Palette.colors[colorIndex], width: widthFor(tool))
                d.lineStyle = lineStyle
                d.arrowHead = arrowHeadStyle
                drafting = d
                needsDisplay = true
                return
            }
            // 编辑贴图时，点贴图以外的地方不响应
            if editTarget != nil, !pinRect.contains(p) { return }
            // 点在选区外：重新框选
            mode = .selecting
            annotations.removeAll()
            releaseFrozen()
            optionsBar?.isHidden = true
            selRect = .zero
            startPoint = p
            needsDisplay = true
            return
        }

        if event.clickCount == 2 {
            if scrollOnRelease, selRect.width > 3, selRect.contains(p) {
                startScrollNow()
                return
            }
            selRect = bounds
            dragPoint = p
            if scrollOnRelease {
                controller.startScroll(viewRect: bounds, screen: shot.screen)
                controller.cancel()
            } else if ocrOnRelease {
                handoffOCR(bounds)
            } else if autoCopyOnRelease {
                copyNow()
            } else {
                enterEditing()
            }
            return
        }
        startPoint = p
        selRect = .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dragPoint = p
        if quadMode {
            if let i = quadDragIndex {
                moveQuadPoint(i, to: p)
            } else if let base = quadMoveFrom {
                var dx = p.x - base.mouse.x
                var dy = p.y - base.mouse.y
                // 不让整个四边形被拖出屏幕
                let xs = base.points.map { $0.x + dx }, ys = base.points.map { $0.y + dy }
                if xs.min()! < 0 { dx -= xs.min()! }
                if xs.max()! > bounds.width { dx -= xs.max()! - bounds.width }
                if ys.min()! < 0 { dy -= ys.min()! }
                if ys.max()! > bounds.height { dy -= ys.max()! - bounds.height }
                quadPoints = base.points.map { NSPoint(x: $0.x + dx, y: $0.y + dy) }
                quadPreviewDirty = true
                renderQuadPreview(force: false)
                needsDisplay = true
            }
            return
        }
        if minimapDragging {
            minimapJump(to: p)
            return
        }
        if let base = moveBase {
            var r = base.rect
            r.origin.x = base.rect.minX + (p.x - base.mouse.x)
            r.origin.y = base.rect.minY + (p.y - base.mouse.y)
            r.origin.x = max(-r.width * 0.25, min(bounds.width - r.width * 0.75, r.origin.x))
            r.origin.y = max(-r.height * 0.25, min(bounds.height - r.height * 0.75, r.origin.y))
            if frozen != nil {
                // 内容跟着框走：标注一起平移，取消隐藏后位置才对得上
                let sx = r.minX - selRect.minX, sy = r.minY - selRect.minY
                if sx != 0 || sy != 0 {
                    for i in annotations.indices { shiftAnnotation(i, dx: sx, dy: sy) }
                }
            }
            selRect = r
            layoutToolbar()
            needsDisplay = true
            return
        }
        if let h = resizeHandle {
            selRect = resized(resizeBase, handle: h, to: p)
            layoutToolbar()
            needsDisplay = true
            return
        }
        if let start = panFrom {
            let target = NSRect(x: start.rect.minX + (p.x - start.mouse.x),
                                y: start.rect.minY + (p.y - start.mouse.y),
                                width: start.rect.width, height: start.rect.height)
            translateContent(dx: target.minX - imageRect.minX, dy: target.minY - imageRect.minY)
            imageRect = target
            needsDisplay = true
            return
        }
        if hoverPending != nil {
            let dist = hypot(p.x - hoverPendingStart.x, p.y - hoverPendingStart.y)
            if dist > 3 {
                hoverPending = nil
                hoverRect = nil
                startPoint = hoverPendingStart
            }
        }
        if mode == .selecting, let s = startPoint {
            selRect = AnnotationRenderer.normalized(s, p)
            needsDisplay = true
            return
        }
        if var d = drafting {
            d.end = p
            if d.kind == .pen || d.kind == .highlight { d.points.append(p) }
            drafting = d
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if quadMode {
            if quadDragIndex != nil || quadMoveFrom != nil {
                quadDragIndex = nil
                quadMoveFrom = nil
                NSCursor.openHand.set()
                renderQuadPreview(force: true)
            }
            needsDisplay = true
            return
        }
        if let h = hoverPending {
            hoverPending = nil
            hoverRect = nil
            selRect = h
            dragPoint = NSPoint(x: h.midX, y: h.midY)
            startPoint = nil
            acceptSelection(h)
            return
        }
        if minimapDragging { minimapDragging = false; needsDisplay = true; return }
        if moveBase != nil { moveBase = nil; NSCursor.arrow.set(); layoutToolbar(); needsDisplay = true; return }
        if resizeHandle != nil { resizeHandle = nil; layoutToolbar(); needsDisplay = true; return }
        if panFrom != nil { panFrom = nil; needsDisplay = true; return }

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
                let freehand = d.kind == .pen || d.kind == .highlight
                let valid = freehand ? d.points.count > 2 : (r.width > 3 || r.height > 3)
                if valid {
                    addAnnotation(d)
                } else if d.kind == .mosaic, r.width > 1 {
                    addAnnotation(d)
                }
                needsDisplay = true
            }
            return
        }

        if editTarget != nil {
            var r = selRect.intersection(pinRect)
            if r.width < 20 || r.height < 20 { r = pinRect }
            selRect = r
            dragPoint = NSPoint(x: r.midX, y: r.midY)
            if annotations.isEmpty { /* 保留已有标注 */ }
            layoutToolbar()
            mode = .editing
            needsDisplay = true
            return
        }

        if selRect.width > 3, selRect.height > 3, scrollOnRelease {
            // 停在“已选好区域”的状态：周围保持压暗遮罩，
            // 用户不动就 3 秒后自动开始，也可以回车/双击立刻开始
            ownRect = selRect
            usingSuggestion = false
            suggestRect = suggestedWindowRect(for: selRect)
            scheduleCountdown()
            needsDisplay = true
            return
        }

        if selRect.width > 3, selRect.height > 3 {
            if ocrOnRelease {
                rememberRegion()
                controller.finishOCR(from: self, rect: selRect)
            } else if autoCopyOnRelease {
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

    /// 从原始截图里干净地裁一块（不带标注），给 OCR 用
    func cropCleanCG(_ r: NSRect) -> CGImage? {
        let k = shot.scale
        let px = CGRect(x: r.minX * k, y: r.minY * k,
                        width: r.width * k, height: r.height * k).integral
        guard px.width > 1, px.height > 1 else { return nil }
        return shot.cg.cropping(to: px)
    }

    // MARK: - 滚动捕获的自动开始

    private func scheduleCountdown() {
        cancelCountdown()
        // 延时捕获里的秒数就是滚动捕获的起始延时，没设就默认 3 秒
        countdownLeft = Settings.captureDelay > 0 ? Settings.captureDelay : 3
        let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.countdownLeft -= 1
            if self.countdownLeft <= 0 {
                timer.invalidate()
                self.countdownTimer = nil
                self.startScrollNow()
            } else {
                self.needsDisplay = true
            }
        }
        RunLoop.main.add(t, forMode: .common)
        countdownTimer = t
        needsDisplay = true
    }

    // MARK: - 悬停识别（还没按下拖动时）

    /// 鼠标停在哪，就把那块“最小规则矩形”框出来；点一下直接选它
    private func updateHoverRect(at p: NSPoint) {
        let canHover = (!quadMode && mode == .selecting && startPoint == nil && selRect.width < 4
                        && !scrollRunning && imageSource == nil && editTarget == nil
                        && countdownLeft == 0)
        guard canHover, AXIsProcessTrusted() else {
            if hoverRect != nil { hoverRect = nil; needsDisplay = true }
            return
        }
        // 别每移动 1px 就查一次 AX，太浪费
        if let last = lastHoverQuery, Date().timeIntervalSince(last.at) < 0.12,
           hypot(p.x - last.point.x, p.y - last.point.y) < 6 { return }
        lastHoverQuery = (p, Date())

        let scr = shot.screen
        let H = NSScreen.screens.first?.frame.maxY ?? scr.frame.maxY
        let global = CGPoint(x: p.x + scr.frame.minX, y: p.y + (H - scr.frame.maxY))
        let win = HoverRegion.windowRect(at: global)

        // ① 先用辅助功能（AX）识别，快、而且能精确到列表项、按钮这一级
        var g = HoverRegion.detect(at: global, limitTo: scr)
        // AX 只给回整个窗口（很多自绘界面的 App 就是这样，比如微信）＝没识别出东西
        if let a = g, let w = win,
           a.width * a.height > w.width * w.height * 0.6 {
            g = nil
        }
        // ② AX 没结果就用像素法兜底：从光标处的颜色往外做连通区域填充，取它的外接矩形
        if g == nil, let w = win, let f = floodRect(at: p, window: w) {
            g = f
        }
        if ProcessInfo.processInfo.environment["SNIPSPOT_HOVERLOG"] != nil {
            let line = "p=\(p) win=\(String(describing: win)) ax=\(String(describing: HoverRegion.detect(at: global, limitTo: scr))) hit=\(String(describing: g))\n"
            if let fh = FileHandle(forWritingAtPath: "/tmp/hovertrace.log") {
                fh.seekToEndOfFile(); fh.write(line.data(using: .utf8)!); try? fh.close()
            } else { FileManager.default.createFile(atPath: "/tmp/hovertrace.log", contents: line.data(using: .utf8)) }
        }
        guard let hit = g else {
            if hoverRect != nil { hoverRect = nil; needsDisplay = true }
            return
        }
        let r = NSRect(x: hit.minX - scr.frame.minX,
                       y: hit.minY - (H - scr.frame.maxY),
                       width: hit.width, height: hit.height)
        if hoverRect != r {
            hoverRect = r
            needsDisplay = true
        }
    }

    /// 像素法兜底：①同色连通块的外接矩形（卡片、气泡、图片、按钮都行）
    /// ②同色块找不出来时，退化成“光标所在那一带内容（文字行）的包围盒”
    private func floodRect(at p: NSPoint, window w: CGRect) -> CGRect? {
        guard let sampler = shot.sampler else { return nil }
        let scr = shot.screen
        let H = NSScreen.screens.first?.frame.maxY ?? scr.frame.maxY
        let scale = shot.scale
        // 窗口（全局左上坐标）→ 视图坐标 → 像素
        let vx0 = (w.minX - scr.frame.minX) * scale
        let vy0 = (w.minY - (H - scr.frame.maxY)) * scale
        let vx1 = (w.maxX - scr.frame.minX) * scale
        let vy1 = (w.maxY - (H - scr.frame.maxY)) * scale
        let clip = (x0: Int(vx0), y0: Int(vy0), x1: Int(vx1), y1: Int(vy1))
        let seedX = Int(p.x * scale), seedY = Int(p.y * scale)
        let clipW = CGFloat(clip.x1 - clip.x0)
        let clipH = CGFloat(clip.y1 - clip.y0)
        let clipArea = clipW * clipH
        let log = ProcessInfo.processInfo.environment["SNIPSPOT_HOVERLOG"] != nil
        func logLine(_ t: String) {
            FileHandle.standardError.write((t + "\n").data(using: .utf8)!)
        }

        func toRect(_ f: PixelSampler.Flood) -> NSRect {
            NSRect(x: CGFloat(f.x0) / scale, y: CGFloat(f.y0) / scale,
                   width: CGFloat(f.width) / scale, height: CGFloat(f.height) / scale)
        }

        // ① 同色连通块
        if let f = sampler.floodBounds(from: seedX, seedY, clip: clip,
                                       tolerance: 14, maxPixels: 1_500_000) {
            let r = toRect(f)
            let foundArea = CGFloat(f.width) * CGFloat(f.height)
            let ok = r.width >= 40 && r.height >= 32 && f.fill >= 0.72 && foundArea < clipArea * 0.92
            if log { logLine("FLOOD1 rect=\(r) fill=\(f.fill) ok=\(ok)") }
            if ok { return r }
        } else if log {
            logLine("FLOOD1 nil（区域太大或太小）")
        }

        // ② 内容行包围盒
        if let f = sampler.inkBounds(seedX: seedX, seedY, clip: clip) {
            let r = toRect(f)
            let foundArea = CGFloat(f.width) * CGFloat(f.height)
            let wPt = clipW / scale
            let hPt = clipH / scale
            let ok = r.width >= 40 && r.height >= 14 && foundArea < clipArea * 0.92
                && r.height < hPt * 0.45 && (r.width < wPt * 0.95 || r.height < 60)
            if log { logLine("FLOOD2 rect=\(r) ok=\(ok)") }
            if ok { return r }
        } else if log {
            logLine("FLOOD2 nil")
        }
        return nil
    }

    /// 直接采用某个矩形作为选区（点选识别出来的那块区域时用）
    private func acceptSelection(_ r: NSRect) {
        if scrollOnRelease {
            ownRect = r
            usingSuggestion = false
            suggestRect = suggestedWindowRect(for: r)
            scheduleCountdown()
            needsDisplay = true
        } else if ocrOnRelease {
            // 点一下自动识别出来的窗口 = 框好这块，跟拖出来一样直接进识别
            rememberRegion()
            handoffOCR(r)
        } else if autoCopyOnRelease {
            copyNow()
        } else {
            enterEditing()
        }
    }

    /// 把一块区域交给 OCR。自检时换成探针，免得真的去识别
    static var debugOCRProbe: ((NSRect) -> Void)?

    private func handoffOCR(_ r: NSRect) {
        if let probe = OverlayView.debugOCRProbe { probe(r); return }
        controller.finishOCR(from: self, rect: r)
    }

    /// 切换“自己的框 / 建议的窗口”时重新给一次倒计时，别让人刚移过去就被抓走
    private func restartCountdown() {
        cancelCountdown()
        scheduleCountdown()
    }

    /// 找出和选区最贴合的窗口（同一块屏上、层级 0、面积够大、覆盖选区的比例最高）
    private func suggestedWindowRect(for rect: NSRect) -> NSRect? {
        let screen = shot.screen
        let H = NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: (rect: NSRect, cover: CGFloat)?
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            if let pid = info[kCGWindowOwnerPID as String] as? Int32, pid == getpid() { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.1 { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"],
                  w > 80, h > 80 else { continue }
            // CG 全局坐标（左上原点）→ 本视图坐标（flipped）
            let vx = x - screen.frame.minX
            let vy = screen.frame.maxY - (H - y)
            let vr = NSRect(x: vx, y: vy, width: w, height: h).insetBy(dx: 1, dy: 1)
            guard vr.intersects(rect) else { continue }
            let inter = vr.intersection(rect)
            let cover = (inter.width * inter.height) / max(1, rect.width * rect.height)
            guard cover > 0.6 else { continue }
            // 和选区几乎重合就没意义，别画两个一模一样的框
            if abs(vr.width - rect.width) < 6, abs(vr.height - rect.height) < 6 { continue }
            if best == nil || cover > best!.cover { best = (vr, cover) }
        }
        return best?.rect
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownLeft = 0
    }

    private func startScrollNow() {
        cancelCountdown()
        guard selRect.width > 3, selRect.height > 3 else { return }
        let rect = selRect
        let wasUsingSuggestion = usingSuggestion
        enterScrollRunning()
        // 关键：先把倒计时/建议框从画面上抹掉再抓第一帧，
        // 否则最后那个数字会被拼进长图（用户看到的 “1” 就是这个问题）
        window?.displayIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self] in
            guard let self else { return }
            self.controller.startScroll(viewRect: rect, screen: self.shot.screen)
            _ = wasUsingSuggestion
        }
    }

    func debugStartCountdown() { scheduleCountdown() }

    /// 调试：模拟“拖完松手”，看窗口建议框长什么样
    func debugSuggest(rect: NSRect) {
        selRect = rect
        ownRect = rect
        usingSuggestion = false
        suggestRect = suggestedWindowRect(for: rect)
        scheduleCountdown()
        needsDisplay = true
        let desc = suggestRect.map { "\($0)" } ?? "无"
        FileHandle.standardError.write("建议窗口：\(desc)\n".data(using: .utf8)!)
    }

    func debugScrollRunning(_ rect: NSRect) {
        selRect = rect
        dragPoint = NSPoint(x: -1000, y: -1000)
        enterScrollRunning()
    }

    /// 进入“滚动捕获进行中”的遮罩状态
    func enterScrollRunning() {
        scrollRunning = true
        dragPoint = NSPoint(x: -1000, y: -1000)
        window?.ignoresMouseEvents = true
        window?.makeFirstResponder(nil)
        needsDisplay = true
    }

    /// 用上一次的选区直接进入编辑
    func applyPreset(_ rect: NSRect) {
        var r = rect.intersection(bounds)
        if r.width < 8 || r.height < 8 { r = bounds }
        selRect = r
        dragPoint = NSPoint(x: r.midX, y: r.midY)
        enterEditing()
    }

    /// 记下这次的选区，供“捕获上次区域”复用
    private func rememberRegion() {
        guard imageSource == nil else { return }
        let r = selRect.intersection(bounds)
        guard r.width > 4, r.height > 4 else { return }
        let f = shot.screen.frame
        Settings.saveLastRegion(NSRect(x: f.minX + r.minX, y: f.maxY - r.maxY,
                                       width: r.width, height: r.height))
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
        if quadMode, quadKey(event) { return true }
        if event.keyCode == 53 { // Esc
            if !sizeFields.isEmpty {
                closeSizeFields()
                needsDisplay = true
                return true
            }
            if textField != nil { finishTextInput(commit: false) }
            else { controller.cancel() }
            return true
        }
        if mode == .selecting {
            if event.keyCode == 36 || event.keyCode == 76 { // Enter
                if scrollOnRelease, selRect.width > 3 {
                    startScrollNow()
                    return true
                }
                if ocrOnRelease {
                    handoffOCR(selRect.width > 3 ? selRect : bounds)
                    return true
                }
                selRect = bounds
                enterEditing()
                return true
            }
            return false
        }
        if event.keyCode == 49 { // 空格
            toggleToolbarHidden()
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 { commitCopy(); return true }
        if mods.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": commitCopy(); return true
            case "s": commitSave(); return true
            case "t", "p": commitPin(); return true
            case "z":
                // 工具栏收着也要能撤销，不然按了没反应像坏了；顺手展开，让撤销结果看得见
                if toolbarHidden { toggleToolbarHidden() }
                undo()
                return true
            default: break
            }
        }
        if !toolbarHidden, let ch = event.charactersIgnoringModifiers,
           let n = Int(ch), n >= 1, n <= Tool.allCases.count {
            tool = Tool(rawValue: n - 1)!
            needsDisplay = true
            return true
        }
        return false
    }

    private func undo() {
        if !annotations.isEmpty { annotations.removeLast() }
        // 标注全撤掉就放掉底图，回到"拖动即重新框选"
        if annotations.isEmpty { releaseFrozen() }
        needsDisplay = true
    }

    /// 加一条标注。第一条标注落下时顺手把底图锁住——之后屏幕内容再变也不影响这张图
    private func addAnnotation(_ a: Annotation) {
        annotations.append(a)
        if frozen == nil { lockFrozenContent() }
    }

    private func releaseFrozen() {
        frozen = nil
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

        let oversized = selRect.width > bounds.width - 16 || selRect.height > bounds.height - 16
        let y: CGFloat
        if oversized {
            y = bounds.height - h - 18
        } else if selRect.maxY + h + 14 < bounds.height {
            y = selRect.maxY + 12
        } else {
            y = max(8, selRect.minY - h - 12)
        }
        let x = oversized ? (bounds.width - width) / 2
                          : min(max(8, selRect.midX - width / 2), bounds.width - width - 8)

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
        layoutOptionsBar()
        needsDisplay = true
    }

    private(set) var toolbarRect: NSRect = .zero
    /// 空格隐藏工具栏（再按一次回来）
    private var toolbarHidden = false
    /// 冻结底图：**一旦画过标注就生成**，内容是当时选区的画面（不含标注）。
    /// 之后不管收起还是展开操作栏、怎么拖框，底图都锁死在这张图上，不会换成屏幕新内容；
    /// 没标注时为空——那时拖动就是重新框选，底下内容照常跟着换。
    private var frozen: NSImage?
    /// 空格：收起 / 展开操作栏。收起时把当前选区内容冻结成一张图。
    ///
    /// 两条语义要分清（这也是最容易搞混的地方）：
    /// - 画过标注：底图立刻冻结，之后收起工具栏、拖动选框都只挪框、不换屏内容，标注跟着框走。
    /// - 从没画过：不冻结，收起工具栏后的拖动等于重新框选，底下画面实时跟着变。
    private func toggleToolbarHidden() {
        if textField != nil { finishTextInput(commit: true) }
        drafting = nil
        let willHide = !toolbarHidden
        if willHide {
            if frozen == nil && !annotations.isEmpty {
                lockFrozenContent()      // 第一次画了标注才需要锁底图
            }
        } else {
            layoutToolbar()          // 展开：底图照旧锁着，不因为展开就换回屏幕内容
        }
        toolbarHidden.toggle()
        optionsBar?.isHidden = toolbarHidden
        needsDisplay = true

        // 收起时给一句反馈：用户按空格就是想「先看看图」，得知道标注没丢、底图已经定住。
        if willHide {
            Toast.show(collapseMessage(), near: NSPoint(x: selRect.midX, y: selRect.minY - 26))
        }
    }

    /// 空格收起操作栏时那句话。抽出来是为了能自检、也方便以后改文案只改一处。
    func collapseMessage() -> String {
        if annotations.isEmpty {
            return "已收起操作栏 · 拖动可重新框选"
        }
        return "已保留 \(annotations.count) 笔标注 · 底图已定住 · 空格继续编辑"
    }

    /// 把一条标注整体平移
    private func shiftAnnotation(_ i: Int, dx: CGFloat, dy: CGFloat) {
        annotations[i].start.x += dx; annotations[i].start.y += dy
        annotations[i].end.x += dx; annotations[i].end.y += dy
        for k in annotations[i].points.indices {
            annotations[i].points[k].x += dx
            annotations[i].points[k].y += dy
        }
    }
    private var resizeHandle: ResizeHandle?
    private var resizeBase: NSRect = .zero
    private var moveBase: (mouse: NSPoint, rect: NSRect)?
    private var moveHover = false

    enum ResizeHandle { case tl, t, tr, l, r, bl, b, br }

    private func updateHiddenCursor(_ p: NSPoint) {
        guard mode == .editing, toolbarHidden, editTarget == nil else { return }
        if selRect.insetBy(dx: -1, dy: -1).contains(p) { NSCursor.openHand.set() }
        else { NSCursor.arrow.set() }
    }

    private func hitToolbar(_ p: NSPoint) -> Int? {
        guard mode == .editing, !toolbarHidden, toolbarRect.contains(p) else { return nil }
        return toolbarItems.firstIndex { $0.rect.contains(p) }
    }

    private func perform(action: ToolbarItem.Kind) {
        switch action {
        case .tool(let t):
            tool = t
            syncOptionsFromLast()
        case .color(let i):
            colorIndex = i
            // 颜色改的是"当前最后一个动作"；还没画过东西就只影响下一笔
            if let last = annotations.indices.last {
                annotations[last].color = Palette.colors[i]
            }
        case .undo: undo()
        case .copy: commitCopy()
        case .save: commitSave()
        case .pin: commitPin()
        case .close: controller.cancel()
        }
    }

    // MARK: - 标注参数条（粗细 / 箭头样式 / 字体）

    /// 当前工具该用的宽度：马赛克是颗粒、其它是线宽
    private func widthValue(for t: Tool) -> CGFloat {
        switch t {
        case .mosaic: return mosaicWidth
        case .text: return textFontSize
        case .highlight: return highlightWidth
        default: return lineWidth
        }
    }

    private func widthFor(_ t: Tool) -> CGFloat {
        if let last = annotations.last, last.kind == t {
            return t == .text ? max(10, last.fontSize) : last.width
        }
        return widthValue(for: t)
    }

    /// 切到某个工具时，把参数条同步成"这个工具上一笔"的设置（没有就用默认值）
    private func syncOptionsFromLast() {
        guard let last = annotations.last, last.kind == tool else {
            layoutOptionsBar()
            return
        }
        switch tool {
        case .text:
            textFontSize = max(10, last.fontSize)
            textFontName = last.fontName
        case .mosaic:
            mosaicWidth = last.width
        case .highlight:
            highlightWidth = last.width
        case .number:
            break
        default:
            lineWidth = last.width
        }
        if tool == .rect || tool == .ellipse || tool == .arrow || tool == .pen || tool == .highlight {
            lineStyle = last.lineStyle
        }
        if tool == .arrow { arrowHeadStyle = last.arrowHead }
        layoutOptionsBar()
    }

    private func ensureOptionsBar() -> ToolOptionsBar {
        if let b = optionsBar { return b }
        let b = ToolOptionsBar(frame: NSRect(x: 0, y: 0, width: 120, height: ToolOptionsBar.height))
        b.onWidth = { [weak self] v in self?.applyWidth(v) }
        b.onLineStyle = { [weak self] st in self?.applyLineStyle(st) }
        b.onArrowHead = { [weak self] h in self?.applyArrowHead(h) }
        b.onFont = { [weak self] name, size in self?.applyFont(name: name, size: size) }
        addSubview(b)
        optionsBar = b
        return b
    }

    /// 粗细：当前工具上一笔就是这个工具时，改的是那一笔；否则只作为下一笔的默认值
    private func applyWidth(_ v: CGFloat) {
        switch tool {
        case .mosaic: mosaicWidth = v
        case .text: textFontSize = v
        case .highlight: highlightWidth = v
        default: lineWidth = v
        }
        if let i = annotations.indices.last, annotations[i].kind == tool {
            switch tool {
            case .text: annotations[i].fontSize = v
            case .number: break
            default: annotations[i].width = v
            }
        }
        needsDisplay = true
    }

    private func applyLineStyle(_ st: LineStyle) {
        lineStyle = st
        if let i = annotations.indices.last, annotations[i].kind == tool {
            annotations[i].lineStyle = st
        }
        needsDisplay = true
    }

    private func applyArrowHead(_ h: ArrowHead) {
        arrowHeadStyle = h
        if let i = annotations.indices.last, annotations[i].kind == .arrow {
            annotations[i].arrowHead = h
        }
        needsDisplay = true
    }

    private func applyFont(name: String, size: CGFloat) {
        textFontName = name
        textFontSize = size
        if let i = annotations.indices.last, annotations[i].kind == .text {
            annotations[i].fontName = name
            annotations[i].fontSize = size
        }
        needsDisplay = true
    }

    /// 把参数条摆到工具栏下方（下方放不下就放上方），并按当前工具决定显示哪些控件
    private func layoutOptionsBar() {
        guard mode == .editing, !toolbarHidden, toolbarRect != .zero, tool != .number else {
            optionsBar?.isHidden = true
            return
        }
        let bar = ensureOptionsBar()
        bar.configure(tool: tool, width: widthFor(tool), lineStyle: lineStyle,
                      arrowHead: arrowHeadStyle, fontName: textFontName, fontSize: textFontSize)
        let w = bar.frame.width
        let below = toolbarRect.maxY + 6
        var y = below
        if below + ToolOptionsBar.height > bounds.maxY - 6 {
            y = max(6, toolbarRect.minY - ToolOptionsBar.height - 6)
        }
        let x = min(max(8, toolbarRect.midX - w / 2), bounds.width - w - 8)
        bar.frame = NSRect(x: x, y: y, width: w, height: ToolOptionsBar.height)
        bar.isHidden = false
        addSubview(bar)   // 保持最上层，别被别的画覆盖
    }

    // MARK: - 序号标记

    private func placeNumber(at p: NSPoint) {
        let n = annotations.filter { $0.kind == .number }.count + 1
        var a = Annotation(kind: .number, start: p, end: p)
        a.number = n
        a.color = Palette.colors[colorIndex]
        a.width = lineWidth
        addAnnotation(a)
        layoutOptionsBar()
        needsDisplay = true
    }

    /// 调试：一次性放三个序号
    func debugNumbers() {
        let base = NSPoint(x: selRect.minX + 60, y: selRect.minY + 60)
        for i in 0..<3 { placeNumber(at: NSPoint(x: base.x + CGFloat(i) * 46, y: base.y)) }
    }

    // MARK: - 文字

    private func beginTextInput(at p: NSPoint) {
        finishTextInput(commit: true)
        textAnchor = p
        let f = NSTextField(frame: NSRect(x: p.x, y: p.y - textFontSize / 2 - 4,
                                         width: max(220, textFontSize * 6), height: textFontSize + 12))
        f.font = textFontName.isEmpty
            ? .systemFont(ofSize: textFontSize, weight: .semibold)
            : (NSFont(name: textFontName, size: textFontSize) ?? .systemFont(ofSize: textFontSize, weight: .semibold))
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
            a.fontSize = max(10, textFontSize)
            a.fontName = textFontName
            addAnnotation(a)
        }
        needsDisplay = true
    }

    // MARK: - 导出

    /// 调试：模拟“框选完但还没开始滚动捕获”的状态
    func debugScrollSelect(_ r: NSRect) {
        selRect = r
        dragPoint = NSPoint(x: r.midX, y: r.midY)
        startPoint = nil
        mode = .selecting
        needsDisplay = true
    }

    func debugSelect(_ r: NSRect) {
        selRect = r
        mode = .editing
        needsDisplay = true
    }

    /// 调试：走 mouseUp 里「点一下悬停识别出来的那块」那条分支
    func debugHoverClick(_ r: NSRect) {
        hoverPending = r
        hoverPendingStart = NSPoint(x: r.midX, y: r.midY)
        selRect = r
        dragPoint = NSPoint(x: r.midX, y: r.midY)
        startPoint = nil
        acceptSelection(r)
    }

    func debugAnnotate() {
        var a = Annotation(kind: .arrow, start: NSPoint(x: selRect.minX + 40, y: selRect.minY + 40),
                           end: NSPoint(x: selRect.minX + 240, y: selRect.minY + 160))
        a.color = .systemRed
        a.width = 4
        addAnnotation(a)
        var t = Annotation(kind: .text, start: NSPoint(x: selRect.minX + 40, y: selRect.minY + 200), end: .zero)
        t.text = "方向测试 ABC"
        t.color = .systemBlue
        t.width = 3
        addAnnotation(t)
        var m = Annotation(kind: .mosaic, start: NSPoint(x: selRect.minX + 300, y: selRect.minY + 240),
                           end: NSPoint(x: selRect.minX + 460, y: selRect.minY + 340))
        m.color = .black
        m.width = 3
        addAnnotation(m)
    }

    /// 调试：走真正的"贴图"路径，用来核对贴图窗口位置
    func debugPin() {
        commitPin()
    }

    /// 把当前选区的画面（不含标注）锁成底图，同时备一份马赛克取样源
    private func lockFrozenContent() {
        // 长图编辑 / 贴图编辑的底图本来就是静态的，再冻结一次只会把底图换成空画面（曾经就是这里把画布变空白）
        guard imageSource == nil, editTarget == nil else { return }
        guard selRect.width > 4, selRect.height > 4 else { return }
        guard let img = renderRegion(selRect.intersection(bounds), withAnnotations: false) else { return }
        frozen = img
    }

    /// 把某块屏幕区域渲染成图；includeAnnotations 决定要不要把标注画上去
    private func renderRegion(_ r: NSRect, withAnnotations: Bool) -> NSImage? {
        guard r.width > 1, r.height > 1 else { return nil }
        let s = pxScale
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
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: 0, y: r.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -r.minX, y: -r.minY)
        // 底图跟着模式走：长图用 imageCG、贴图用 pinSource、实时截图才用 shot.cg
        if let cg = imageCG {
            ImageDraw.upright(cg, in: imageRect)
        } else if let pin = pinSource {
            ImageDraw.upright(pin, in: pinRect)
        } else {
            ImageDraw.upright(shot.cg, in: bounds)
        }
        if withAnnotations {
            AnnotationRenderer.draw(annotations, mosaicSource: mosaicSource, imageFrame: sourceFrame)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: r.width, height: r.height))
    }

    func renderResult() -> NSImage? {
        if frozen != nil { return renderFrozenResult() }
        if imageSource != nil { return renderImageResult() }
        if editTarget != nil { return renderPinResult() }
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
        AnnotationRenderer.draw(annotations, mosaicSource: shot.image, imageFrame: bounds)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: r.width, height: r.height))
    }

    /// 有冻结底图时的导出：底图 + 标注（标注仍在 view 坐标里，所以画布以选区左上为原点）
    private func renderFrozenResult() -> NSImage? {
        finishTextInput(commit: true)
        let r = selRect.intersection(bounds)
        guard r.width > 1, r.height > 1, let f = frozen else { return nil }
        let s = pxScale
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
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: 0, y: r.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -r.minX, y: -r.minY)
        ImageDraw.upright(f, in: selRect)
        AnnotationRenderer.draw(annotations, mosaicSource: frozen, imageFrame: selRect)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: r.width, height: r.height))
    }

    private func copyNow() {
        rememberRegion()
        guard let img = renderResult() else { controller.cancel(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([img])
        History.add(img)
        controller.finish(message: nil)
    }

    private func commitCopy() {
        rememberRegion()
        guard let img = renderResult() else { controller.cancel(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([img])
        History.add(img)
        controller.finish(message: "已复制到剪贴板")
    }

    private func commitSave() {
        rememberRegion()
        guard let img = renderResult() else { controller.cancel(); return }
        History.add(img)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "SnipSpot-\(fmt.string(from: Date())).png"
        SaveDir.apply(to: panel, fallback: FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first)
        controller.hideOverlaysForPanel()
        panel.begin { resp in
            if resp == .OK, let url = panel.url,
               let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let rep = NSBitmapImageRep(cgImage: cg)
                let data = rep.representation(using: .png, properties: [:])
                if let data { try? data.write(to: url) }
                SaveDir.note(url)
            }
            self.controller.finish(message: nil)
        }
    }

    private func commitPin() {
        rememberRegion()
        guard let img = renderResult() else { controller.cancel(); return }
        let historyURL = History.add(img)
        if let target = editTarget {
            controller.finish(message: nil)
            // 先挂上新历史文件，再换图：setImage 会把画面写回 historyKey 指向的文件，
            // 顺序反了就会把「原来那张」的历史也覆盖成编辑后的样子
            target.historyKey = historyURL?.lastPathComponent
            target.setImage(img)
            return
        }
        // selRect 是"窗口内 flipped 坐标"（左上为原点、y 向下），
        // 贴图窗口用的是屏幕全局坐标（左下原点），必须换算，否则贴图会跑到别处。
        let r = selRect.intersection(bounds)
        let frame = shot.screen.frame
        let origin = NSPoint(x: frame.minX + r.minX, y: frame.maxY - r.maxY)
        controller.finish(message: nil)
        PinManager.pin(image: img, at: origin, screen: shot.screen, history: historyURL)
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current else { return }
        if let src = imageSource {
            drawImageEditor(src)
            return
        }
        if scrollRunning {
            drawScrollRunningMask()
            return
        }
        ensureQuadStarted()
        if quadMode {
            drawQuadMode()
            return
        }
        ctx.imageInterpolation = .high
        ImageDraw.upright(shot.cg, in: bounds)
        // 编辑贴图时用贴图自己的画面盖住那一块，保证预览与真实贴图完全一致
        if editTarget != nil, let pinSource {
            ImageDraw.upright(pinSource, in: pinRect)
        }

        // 遮罩：选区外压暗（贴图编辑时不压，直接对着桌面标注）
        if editTarget == nil {
            let mask = NSBezierPath(rect: bounds)
            if selRect.width > 0 {
                mask.append(NSBezierPath(rect: selRect).reversed)
            }
            NSColor.black.withAlphaComponent(0.45).setFill()
            mask.windingRule = .evenOdd
            mask.fill()
        }


        if mode == .editing {
            ctx.saveGraphicsState()
            NSBezierPath(rect: selRect).addClip()
            if let f = frozen {
                // 有标注之后底图就是这张冻结图，拖动时是"这张图"在动，屏幕新内容不再进来
                ImageDraw.upright(f, in: selRect)
                AnnotationRenderer.draw(annotations, mosaicSource: frozen, imageFrame: selRect)
                if let d = drafting {
                    AnnotationRenderer.draw([d], mosaicSource: frozen, imageFrame: selRect)
                }
            } else {
                AnnotationRenderer.draw(annotations, mosaicSource: mosaicSource, imageFrame: sourceFrame)
                if let d = drafting {
                    AnnotationRenderer.draw([d], mosaicSource: mosaicSource, imageFrame: sourceFrame)
                }
            }
            ctx.restoreGraphicsState()
            drawSelectionFrame()
            drawToolbar()
            return
        }

        drawHoverRect()
        drawSelectionFrame()
        drawSuggestionFrame()

        if scrollOnRelease, countdownLeft > 0, selRect.width > 3 {
            drawCountdownBadge()
        }

        if let s = startPoint {
            let r = AnnotationRenderer.normalized(s, dragPoint)
            drawSizeLabel(r)
        } else {
            drawHint()
        }
        drawMagnifier()
    }

    /// 还没开始拖时，把光标下识别出来的那块区域框出来（点一下就选它）
    private func drawHoverRect() {
        guard mode == .selecting, let h = hoverRect, selRect.width < 4, !scrollRunning else { return }
        let path = NSBezierPath(roundedRect: h, xRadius: 3, yRadius: 3)
        NSColor.white.withAlphaComponent(0.07).setFill()
        path.fill()
        NSColor.white.withAlphaComponent(0.95).setStroke()
        path.lineWidth = 1.6
        path.stroke()

        let text = "\(Int(h.width.rounded())) × \(Int(h.height.rounded())) · 单击选中这块"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let ts = (text as NSString).size(withAttributes: attrs)
        var ly = h.maxY + 4
        if ly + ts.height + 6 > bounds.maxY { ly = h.maxY - ts.height - 8 }
        let bg = NSRect(x: h.minX, y: ly - 2, width: ts.width + 12, height: ts.height + 4)
        NSColor.black.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 4, yRadius: 4).fill()
        (text as NSString).draw(at: NSPoint(x: bg.minX + 6, y: ly), withAttributes: attrs)
    }

    /// 滚动捕获松手后：把“识别到的窗口”用虚线框出来，
    /// 鼠标移进来点一下就用整个窗口，移回自己框的范围就还是用自己框的
    private func drawSuggestionFrame() {
        guard scrollOnRelease, countdownLeft > 0, let sug = suggestRect else { return }
        let target: NSRect
        let label: String
        if usingSuggestion {
            // 当前生效的是窗口，把自己原来的框用虚线标出来提示可以退回去
            guard ownRect.width > 3 else { return }
            target = ownRect
            label = "你框的区域 · 移回这里就用它"
        } else {
            target = sug
            label = "识别到窗口 \(Int(sug.width)) × \(Int(sug.height)) · 移进来点一下用整个窗口"
        }
        let path = NSBezierPath(roundedRect: target.insetBy(dx: -1, dy: -1), xRadius: 3, yRadius: 3)
        path.lineWidth = 1.4
        path.setLineDash([6, 4], count: 2, phase: 0)
        (usingSuggestion ? NSColor.white.withAlphaComponent(0.85) : NSColor.systemTeal)
            .withAlphaComponent(usingSuggestion ? 0.85 : 0.95).setStroke()
        path.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let ts = (label as NSString).size(withAttributes: attrs)
        var ly = target.maxY + 6
        if ly + ts.height + 8 > bounds.maxY { ly = target.maxY - ts.height - 10 }
        let bg = NSRect(x: target.minX, y: ly - 3, width: ts.width + 14, height: ts.height + 6)
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 5, yRadius: 5).fill()
        (label as NSString).draw(at: NSPoint(x: bg.minX + 7, y: ly), withAttributes: attrs)
    }

    /// 滚动截图进行中：窗口透明，选区内直接透出真实屏幕（内容自己在滚），
    /// 选区外压暗，白框标出“只在这个框里滚、只截这个框”
    private func drawScrollRunningMask() {
        let path = NSBezierPath(rect: bounds)
        path.append(NSBezierPath(rect: selRect).reversed)
        path.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.45).setFill()
        path.fill()

        // 边框整个画在选区外面，别让 1px 白线被一起截进长图
        let border = NSBezierPath(rect: selRect.insetBy(dx: -1.6, dy: -1.6))
        border.lineWidth = 1.2
        NSColor.white.withAlphaComponent(0.9).setStroke()
        border.stroke()
    }

    /// 选区正中间的大号倒计时（延时捕获 / 滚动捕获都从松手开始数）
    private func drawCountdownBadge() {
        let center = NSPoint(x: selRect.midX, y: selRect.midY)
        let r: CGFloat = min(64, max(34, min(selRect.width, selRect.height) * 0.16))
        let circle = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r,
                                                 width: r * 2, height: r * 2))
        NSColor.black.withAlphaComponent(0.55).setFill()
        circle.fill()
        NSColor.white.withAlphaComponent(0.85).setStroke()
        circle.lineWidth = 2
        circle.stroke()

        let number = "\(countdownLeft)"
        let numAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: r * 1.05, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let ns = (number as NSString).size(withAttributes: numAttrs)
        (number as NSString).draw(at: NSPoint(x: center.x - ns.width / 2, y: center.y - ns.height / 2),
                                  withAttributes: numAttrs)

        let tip = "秒后开始滚动捕获 · 回车立即开始"
        let tipAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92)
        ]
        let ts = (tip as NSString).size(withAttributes: tipAttrs)
        let tipY = min(center.y + r + 8, selRect.maxY - ts.height - 6)
        let padding: CGFloat = 8
        let bg = NSRect(x: center.x - ts.width / 2 - padding, y: tipY - 3,
                        width: ts.width + padding * 2, height: ts.height + 6)
        NSColor.black.withAlphaComponent(0.5).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 6, yRadius: 6).fill()
        (tip as NSString).draw(at: NSPoint(x: center.x - ts.width / 2, y: tipY), withAttributes: tipAttrs)
    }

    private func drawImageEditor(_ img: NSImage) {
        NSColor.black.withAlphaComponent(0.62).setFill()
        bounds.fill()
        if let imageCG { ImageDraw.upright(imageCG, in: imageRect) }

        if mode == .editing {
            let ctx = NSGraphicsContext.current
            ctx?.saveGraphicsState()
            NSBezierPath(rect: selRect).addClip()
            AnnotationRenderer.draw(annotations, mosaicSource: mosaicSource, imageFrame: imageRect)
            if let d = drafting {
                AnnotationRenderer.draw([d], mosaicSource: mosaicSource, imageFrame: imageRect)
            }
            ctx?.restoreGraphicsState()
            drawSelectionFrame()
            drawToolbar()
            drawMinimap()
        } else {
            drawSelectionFrame()
            drawHint()
        }
    }


    // MARK: - 缩略图（放大超出屏幕时导航用）

    private var minimapVisible: Bool {
        guard imageSource != nil, imageCG != nil, mode == .editing else { return false }
        return imageRect.width > bounds.width + 0.5 || imageRect.height > bounds.height + 0.5
    }

    private func layoutMinimap() {
        guard minimapVisible, let cg = imageCG else {
            minimapPanel = .zero
            minimapContent = .zero
            return
        }
        let pad: CGFloat = 5
        let aspect = CGFloat(cg.width) / CGFloat(max(1, cg.height))
        var h = min(bounds.height * 0.45, 300)
        var w = h * aspect
        let maxW: CGFloat = 126
        if w > maxW { w = maxW; h = w / aspect }
        if h > bounds.height * 0.45 { h = bounds.height * 0.45; w = h * aspect }
        let panelW = w + pad * 2
        let panelH = h + pad * 2
        minimapPanel = NSRect(x: max(10, bounds.width - panelW - 14),
                              y: max(10, (bounds.height - panelH) / 2 - 11),
                              width: panelW, height: panelH)
        minimapContent = NSRect(x: minimapPanel.minX + pad, y: minimapPanel.minY + pad,
                                width: w, height: h)
    }

    private func drawMinimap() {
        guard minimapVisible else { return }
        layoutMinimap()
        guard minimapPanel.width > 4, let cg = imageCG else { return }
        let bg = NSBezierPath(roundedRect: minimapPanel, xRadius: 7, yRadius: 7)
        NSColor.black.withAlphaComponent(0.6).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.22).setStroke()
        bg.lineWidth = 1
        bg.stroke()
        ImageDraw.upright(cg, in: minimapContent)

        let vis = bounds.intersection(imageRect)
        guard !vis.isEmpty else { return }
        let k = minimapContent.width / max(1, imageRect.width)
        let v = NSRect(x: minimapContent.minX + (vis.minX - imageRect.minX) * k,
                       y: minimapContent.minY + (vis.minY - imageRect.minY) * k,
                       width: max(4, vis.width * k), height: max(4, vis.height * k))
        NSColor.controlAccentColor.withAlphaComponent(0.95).setStroke()
        let path = NSBezierPath(rect: v)
        path.lineWidth = 1.5
        path.stroke()

        let tip = "缩略图"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.75)
        ]
        let ts = (tip as NSString).size(withAttributes: attrs)
        (tip as NSString).draw(at: NSPoint(x: minimapPanel.midX - ts.width / 2,
                                           y: minimapPanel.maxY + 3), withAttributes: attrs)
    }

    /// 点/拖缩略图：把那一块挪到屏幕中间
    private func minimapJump(to p: NSPoint) {
        guard minimapContent.width > 1, imageRect.width > 1 else { return }
        let fx = min(1, max(0, (p.x - minimapContent.minX) / minimapContent.width))
        let fy = min(1, max(0, (p.y - minimapContent.minY) / minimapContent.height))
        let target = NSPoint(x: imageRect.minX + fx * imageRect.width,
                             y: imageRect.minY + fy * imageRect.height)
        let dx = bounds.midX - target.x
        let dy = bounds.midY - target.y
        imageRect.origin.x += dx
        imageRect.origin.y += dy
        translateContent(dx: dx, dy: dy)
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        guard imageSource != nil, mode == .editing else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 3
        let factor = 1 + delta * 0.012
        zoomImage(by: factor, around: zoomAnchor(convert(event.locationInWindow, from: nil)))
    }

    override func magnify(with event: NSEvent) {
        guard imageSource != nil, mode == .editing else {
            super.magnify(with: event)
            return
        }
        zoomImage(by: 1 + event.magnification,
                  around: zoomAnchor(convert(event.locationInWindow, from: nil)))
    }

    /// 光标在图上就以光标为中心缩放，否则以当前可视区域的中心缩放
    private func zoomAnchor(_ p: NSPoint) -> NSPoint {
        if imageRect.contains(p) { return p }
        let vis = bounds.intersection(imageRect)
        if !vis.isEmpty { return NSPoint(x: vis.midX, y: vis.midY) }
        return NSPoint(x: bounds.midX, y: bounds.midY)
    }

    private func zoomImage(by factor: CGFloat, around p: NSPoint) {
        let old = imageRect
        guard old.width > 1 else { return }
        let maxW = max(bounds.width * 5, CGFloat(imageCG?.width ?? 1600))
        var w = old.width * factor
        w = min(maxW, max(80, w))
        let k = w / old.width
        let h = old.height * k
        let origin = NSPoint(x: p.x - (p.x - old.minX) * k, y: p.y - (p.y - old.minY) * k)
        imageRect = NSRect(x: origin.x, y: origin.y, width: w, height: h)
        imageScale = (imageCG.map { CGFloat($0.width) } ?? w) / w
        scaleContent(by: k, pivot: p)
        needsDisplay = true
        if let px = imageCG?.width, px > 0 {
            let shown = w * (window?.backingScaleFactor ?? 2)
            ZoomBadge.show(percent: Int((shown / CGFloat(px) * 100).rounded()), anchor: window?.frame)
        }
    }

    private func scaleContent(by k: CGFloat, pivot p: NSPoint) {
        func tp(_ q: NSPoint) -> NSPoint {
            NSPoint(x: p.x + (q.x - p.x) * k, y: p.y + (q.y - p.y) * k)
        }
        selRect = NSRect(x: tp(selRect.origin).x, y: tp(selRect.origin).y,
                         width: selRect.width * k, height: selRect.height * k)
        for i in annotations.indices {
            annotations[i].start = tp(annotations[i].start)
            annotations[i].end = tp(annotations[i].end)
            annotations[i].points = annotations[i].points.map(tp)
        }
        layoutToolbar()
    }

    private func translateContent(dx: CGFloat, dy: CGFloat) {
        selRect.origin.x += dx
        selRect.origin.y += dy
        for i in annotations.indices {
            annotations[i].start.x += dx
            annotations[i].start.y += dy
            annotations[i].end.x += dx
            annotations[i].end.y += dy
            annotations[i].points = annotations[i].points.map { NSPoint(x: $0.x + dx, y: $0.y + dy) }
        }
        layoutToolbar()
    }

    private func drawSelectionFrame() {
        guard selRect.width > 0 else { return }
        let path = NSBezierPath(rect: selRect)
        path.lineWidth = 1
        NSColor.white.withAlphaComponent(0.95).setStroke()
        path.stroke()

        if mode == .editing, editTarget != nil {
            // 贴图编辑：只留边框，不给把手和尺寸角标（尺寸由贴图自己拖角改）
        } else if mode == .editing, frozen != nil {
            // 底图锁住后框就是一整张图：不放把手（拉了会和标注错位），只留"拖动"抓手
            drawMovePill(selRect)
            drawSizeLabel(selRect)
        } else if mode == .editing {
            // 8 个把手（四角 + 四边中点）
            let hs = handlePoints(selRect)
            let s: CGFloat = 9
            NSColor.white.setFill()
            NSColor.black.withAlphaComponent(0.5).setStroke()
            for pt in hs {
                let r = NSRect(x: pt.x - s / 2, y: pt.y - s / 2, width: s, height: s)
                let bp = NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2)
                bp.lineWidth = 1
                bp.fill()
                bp.stroke()
            }
            drawMovePill(selRect)
            drawSizeLabel(selRect)
        } else {
            let corners: [NSPoint] = [NSPoint(x: selRect.minX, y: selRect.minY),
                                      NSPoint(x: selRect.maxX, y: selRect.minY),
                                      NSPoint(x: selRect.minX, y: selRect.maxY),
                                      NSPoint(x: selRect.maxX, y: selRect.maxY)]
            NSColor.white.setFill()
            for c in corners {
                NSRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5).fill()
            }
        }
    }

    // MARK: - 拉伸 / 拖动

    private func handlePoints(_ r: NSRect) -> [NSPoint] {
        [NSPoint(x: r.minX, y: r.minY), NSPoint(x: r.midX, y: r.minY), NSPoint(x: r.maxX, y: r.minY),
         NSPoint(x: r.minX, y: r.midY), NSPoint(x: r.maxX, y: r.midY),
         NSPoint(x: r.minX, y: r.maxY), NSPoint(x: r.midX, y: r.maxY), NSPoint(x: r.maxX, y: r.maxY)]
    }

    private func hitResizeHandle(_ p: NSPoint) -> ResizeHandle? {
        // 底图锁住之后框就是一整张图：拉伸会把图和标注拉错位，直接不给边角手柄
        guard mode == .editing, frozen == nil else { return nil }
        let list: [(ResizeHandle, NSPoint)] = [
            (.tl, NSPoint(x: selRect.minX, y: selRect.minY)),
            (.t,  NSPoint(x: selRect.midX, y: selRect.minY)),
            (.tr, NSPoint(x: selRect.maxX, y: selRect.minY)),
            (.l,  NSPoint(x: selRect.minX, y: selRect.midY)),
            (.r,  NSPoint(x: selRect.maxX, y: selRect.midY)),
            (.bl, NSPoint(x: selRect.minX, y: selRect.maxY)),
            (.b,  NSPoint(x: selRect.midX, y: selRect.maxY)),
            (.br, NSPoint(x: selRect.maxX, y: selRect.maxY))]
        for (h, c) in list where abs(p.x - c.x) <= 6 && abs(p.y - c.y) <= 6 { return h }
        return nil
    }

    private func resized(_ base: NSRect, handle: ResizeHandle, to p: NSPoint) -> NSRect {
        let minSide: CGFloat = 16
        var x0 = base.minX, y0 = base.minY, x1 = base.maxX, y1 = base.maxY
        switch handle {
        case .tl: x0 = p.x; y0 = p.y
        case .t:  y0 = p.y
        case .tr: x1 = p.x; y0 = p.y
        case .l:  x0 = p.x
        case .r:  x1 = p.x
        case .bl: x0 = p.x; y1 = p.y
        case .b:  y1 = p.y
        case .br: x1 = p.x; y1 = p.y
        }
        x0 = max(0, min(x0, x1 - minSide)); x1 = min(bounds.width, max(x1, x0 + minSide))
        y0 = max(0, min(y0, y1 - minSide)); y1 = min(bounds.height, max(y1, y0 + minSide))
        return NSRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    // MARK: - 调试：模拟拖动（走真实的事件路径）

    func debugSyntheticDrag(from a: NSPoint, to b: NSPoint) {
        guard let win = window else { return }
        func ev(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
            let wp = convert(p, to: nil)
            return NSEvent.mouseEvent(with: type, location: wp, modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: win.windowNumber, context: nil,
                                      eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        mouseDown(with: ev(.leftMouseDown, a))
        for i in 1...10 {
            let f = CGFloat(i) / 10
            mouseDragged(with: ev(.leftMouseDragged,
                                  NSPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)))
        }
        mouseUp(with: ev(.leftMouseUp, b))
    }

    var debugSelRect: NSRect { selRect }
    var debugAnnCount: Int { annotations.count }
    var debugFrozen: Bool { frozen != nil }
    var debugPillRect: NSRect { movePillRect(for: selRect) }
    var debugToolbarHidden: Bool { toolbarHidden }
    func debugPressSpace() {
        guard let win = window,
              let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: win.windowNumber, context: nil,
                                       characters: " ", charactersIgnoringModifiers: " ",
                                       isARepeat: false, keyCode: 49) else { return }
        keyDown(with: e)
    }

    func movePillRect(for r: NSRect) -> NSRect {
        let w: CGFloat = 46, h: CGFloat = 20
        var x = r.midX - w / 2
        let chip = sizeChipParts(for: r).chip
        if chip.maxX + 6 > x { x = chip.maxX + 6 }
        x = max(4, min(bounds.width - w - 4, x))
        var y = r.minY - h - 7
        if y < 2 { y = r.maxY + 7 }
        return NSRect(x: x, y: y, width: w, height: h)
    }

    private func drawMovePill(_ r: NSRect) {
        let pill = movePillRect(for: r)
        guard pill.maxY < bounds.height + 30, pill.width > 0 else { return }
        let bg = NSBezierPath(roundedRect: pill, xRadius: 7, yRadius: 7)
        NSColor(white: 0.15, alpha: 0.9).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.22).setStroke()
        bg.lineWidth = 1
        bg.stroke()
        // ✥ 十字箭头
        let c = NSPoint(x: pill.midX, y: pill.midY)
        let p = NSBezierPath()
        p.lineWidth = 1.3
        p.lineCapStyle = .round
        p.move(to: NSPoint(x: c.x - 6, y: c.y)); p.line(to: NSPoint(x: c.x + 6, y: c.y))
        p.move(to: NSPoint(x: c.x, y: c.y - 5)); p.line(to: NSPoint(x: c.x, y: c.y + 5))
        for (dx, dy, hx, hy) in [(CGFloat(-6), CGFloat(0), CGFloat(1), CGFloat(0)), (6, 0, -1, 0), (0, -5, 0, 1), (0, 5, 0, -1)] {
            p.move(to: NSPoint(x: c.x + dx, y: c.y + dy))
            p.line(to: NSPoint(x: c.x + dx + hx * 3 + (hy != 0 ? -2 : 0), y: c.y + dy + hy * 3 + (hx != 0 ? -2 : 0)))
            p.move(to: NSPoint(x: c.x + dx, y: c.y + dy))
            p.line(to: NSPoint(x: c.x + dx + hx * 3 + (hy != 0 ? 2 : 0), y: c.y + dy + hy * 3 + (hx != 0 ? 2 : 0)))
        }
        NSColor.white.setStroke()
        p.stroke()
    }

    private func pixelSizeText(_ r: NSRect) -> String {
        let w = Int((r.width * pxScale).rounded())
        let h = Int((r.height * pxScale).rounded())
        return "\(w) × \(h)"
    }

    /// 尺寸标签和它右边的比例按钮的位置
    private func sizeNumbers(_ r: NSRect) -> (String, String) {
        let w = Int((r.width * pxScale).rounded())
        let h = Int((r.height * pxScale).rounded())
        return ("\(w)", "\(h)")
    }

    /// 把尺寸标签拆成：[宽度] × [高度]，两段都能单独点进去改
    private func sizeChipParts(for r: NSRect) -> (chip: NSRect, wRect: NSRect, hRect: NSRect, times: NSRect, button: NSRect) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let (wt, ht) = sizeNumbers(r)
        let wW = max(20, (wt as NSString).size(withAttributes: attrs).width + 6)
        let hW = max(20, (ht as NSString).size(withAttributes: attrs).width + 6)
        let sep: CGFloat = 14
        let h = (wt as NSString).size(withAttributes: attrs).height + 6
        var y = r.minY - h - 6
        if y < 2 { y = r.minY + 6 }
        y = min(max(2, y), max(2, bounds.height - h - 2))
        let chipW = wW + sep + hW + 10
        let chipX = min(max(2, r.minX), max(2, bounds.width - chipW - 6))
        let chip = NSRect(x: chipX, y: y, width: chipW, height: h)
        let wRect = NSRect(x: chip.minX + 5, y: chip.minY, width: wW, height: h)
        let times = NSRect(x: wRect.maxX, y: chip.minY, width: sep, height: h)
        let hRect = NSRect(x: times.maxX, y: chip.minY, width: hW, height: h)
        let button = NSRect(x: chip.maxX + 4, y: chip.minY, width: h, height: h)
        return (chip, wRect, hRect, times, button)
    }

    private func sizeChipFrames(for r: NSRect) -> (chip: NSRect, button: NSRect) {
        let p = sizeChipParts(for: r)
        return (p.chip, p.button)
    }

    private func drawSizeLabel(_ r: NSRect) {
        let (chip, wRect, hRect, times, button) = sizeChipParts(for: r)
        let (wt, ht) = sizeNumbers(r)
        NSColor(srgbRed: 0.1, green: 0.11, blue: 0.13, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: chip, xRadius: 4, yRadius: 4).fill()

        // 正在编辑的时候两个数字让位给输入框，中间的 × 留着
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let lineH = (wt as NSString).size(withAttributes: attrs).height
        let ty = chip.midY - lineH / 2
        if sizeFields.isEmpty {
            drawCentered(wt, in: wRect, y: ty, attrs: attrs)
            drawCentered(ht, in: hRect, y: ty, attrs: attrs)
        }
        drawCentered("×", in: times, y: ty, attrs: attrs)

        guard mode == .editing else { return }
        NSColor(srgbRed: 0.1, green: 0.11, blue: 0.13, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: button, xRadius: 4, yRadius: 4).fill()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let glyph = NSBezierPath()
        glyph.move(to: NSPoint(x: button.midX - 4, y: button.midY - 1.5))
        glyph.line(to: NSPoint(x: button.midX, y: button.midY + 2.5))
        glyph.line(to: NSPoint(x: button.midX + 4, y: button.midY - 1.5))
        glyph.lineWidth = 1.6
        glyph.stroke()
    }

    private func drawCentered(_ text: String, in rect: NSRect, y: CGFloat,
                              attrs: [NSAttributedString.Key: Any]) {
        let w = (text as NSString).size(withAttributes: attrs).width
        (text as NSString).draw(at: NSPoint(x: rect.midX - w / 2, y: y), withAttributes: attrs)
    }

    // MARK: - 比例与尺寸

    private let ratioChoices: [(String, CGFloat?)] = [
        ("原始比例", -1), ("自由格式", nil), ("正方形", 1), ("墙纸", -2),
        ("9:16", 9.0 / 16), ("4:5", 4.0 / 5), ("5:7", 5.0 / 7),
        ("3:4", 3.0 / 4), ("3:5", 3.0 / 5), ("2:3", 2.0 / 3)
    ]

    private func showRatioMenu(from rect: NSRect) {
        let menu = NSMenu()
        for (name, _) in ratioChoices {
            let item = NSMenuItem(title: name, action: #selector(ratioChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = name
            item.state = (name == ratioName) ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY + 4), in: self)
    }

    @objc private func ratioChosen(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        applyNamedRatio(name)
        needsDisplay = true
    }

    func debugRatio(_ name: String) { applyNamedRatio(name); needsDisplay = true }

    func debugSize(_ text: String) {
        beginSizeEdit()
        let nums = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        if nums.count >= 2 {
            sizeFields[0].stringValue = "\(nums[0])"
            sizeFields[1].stringValue = "\(nums[1])"
        }
        commitSizeEdit()
    }

    func debugChipFrames() -> (NSRect, NSRect) { sizeChipFrames(for: selRect) }
    func debugOpenSizeEditor(_ focusHeight: Bool) { beginSizeEdit(focusHeight: focusHeight) }
    func debugZoom(_ factor: CGFloat, at p: NSPoint) {
        zoomImage(by: factor, around: zoomAnchor(p))
        needsDisplay = true
    }
    var debugMinimap: (NSRect, NSRect) { layoutMinimap(); return (minimapPanel, minimapContent) }
    var debugImageRect: NSRect { imageRect }
    var debugMinimapVisible: Bool { minimapVisible }
    var debugPixelText: String { pixelSizeText(selRect) }

    private func applyNamedRatio(_ name: String) {
        ratioName = name
        switch name {
        case "自由格式":
            break
        case "原始比例":
            let base = sourceFrame
            applyRatio(base.width / max(1, base.height))
        case "墙纸":
            let f = shot.screen.frame
            applyRatio(f.width / max(1, f.height))
        default:
            if let c = ratioChoices.first(where: { $0.0 == name })?.1, c > 0 { applyRatio(c) }
        }
    }

    /// 以选区左上角为锚点套用宽高比
    private func applyRatio(_ ratio: CGFloat) {
        guard ratio > 0 else { return }
        let anchor = selRect.origin
        var w = selRect.width
        var h = w / ratio
        // 编辑贴图 / 长图时，比例不能超出画面本身的范围
        let limit: NSRect
        if imageSource != nil { limit = imageRect }
        else if editTarget != nil { limit = pinRect }
        else { limit = bounds }
        let maxW = limit.maxX - anchor.x
        let maxH = limit.maxY - anchor.y
        if h > maxH { h = maxH; w = h * ratio }
        if w > maxW { w = maxW; h = w / ratio }
        guard w > 8, h > 8 else { return }
        selRect = NSRect(x: anchor.x, y: anchor.y, width: w, height: h)
        layoutToolbar()
    }

    /// 打开两个输入框：[宽] × [高]，各自独立可改
    private func beginSizeEdit(focusHeight: Bool = false) {
        guard sizeFields.isEmpty else { return }
        let parts = sizeChipParts(for: selRect)
        let (wt, ht) = sizeNumbers(selRect)
        func makeField(_ rect: NSRect, _ text: String) -> NSTextField {
            let f = NSTextField(frame: rect.insetBy(dx: -3, dy: -1))
            f.stringValue = text
            f.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            f.alignment = .center
            f.focusRingType = .none
            f.isBordered = false
            f.drawsBackground = true
            f.backgroundColor = NSColor(srgbRed: 0.1, green: 0.11, blue: 0.13, alpha: 1)
            f.textColor = .white
            f.target = self
            f.action = #selector(commitSizeEdit)
            return f
        }
        let wf = makeField(parts.wRect, wt)
        let hf = makeField(parts.hRect, ht)
        addSubview(wf)
        addSubview(hf)
        sizeFields = [wf, hf]
        wf.nextKeyView = hf
        hf.nextKeyView = wf
        let focus = focusHeight ? hf : wf
        window?.makeFirstResponder(focus)
        focus.currentEditor()?.selectAll(nil)
        needsDisplay = true
    }

    private func closeSizeFields() {
        sizeFields.forEach { $0.removeFromSuperview() }
        sizeFields.removeAll()
        window?.makeFirstResponder(self)
    }

    /// 当前的固定比例（自由格式返回 nil）
    private func fixedRatioValue() -> CGFloat? {
        switch ratioName {
        case "自由格式":
            return nil
        case "原始比例":
            let b = sourceFrame
            return b.width / max(1, b.height)
        case "墙纸":
            let f = shot.screen.frame
            return f.width / max(1, f.height)
        default:
            if let c = ratioChoices.first(where: { $0.0 == ratioName })?.1, c > 0 { return c }
            return nil
        }
    }

    @objc private func commitSizeEdit() {
        guard !sizeFields.isEmpty else { return }
        let texts = sizeFields.map { $0.stringValue }
        closeSizeFields()

        let origin = selRect.origin
        let limit: NSRect
        if imageSource != nil { limit = imageRect }
        else if editTarget != nil { limit = pinRect }
        else { limit = bounds }
        let availW = max(16, (limit.maxX - origin.x) * pxScale)
        let availH = max(16, (limit.maxY - origin.y) * pxScale)

        // 只认数字，且必须落在“从左上角起还有这么多地方”的范围里；瞎填就退回原值
        func sane(_ t: String, _ maxPx: CGFloat) -> CGFloat? {
            let digits = t.filter { $0.isNumber }
            guard let v = Int(digits), v >= 8 else { return nil }
            return min(CGFloat(v), floor(maxPx))
        }
        let oldW = (selRect.width * pxScale).rounded()
        let oldH = (selRect.height * pxScale).rounded()
        var wPx = sane(texts[0], availW) ?? oldW
        var hPx = sane(texts[1], max(16, availH)) ?? oldH
        let widthChanged = abs(wPx - oldW) > 0.5
        let heightChanged = abs(hPx - oldH) > 0.5
        // 两个数都自己改了，就按他填的来（顺手切成自由格式）；只改一边才跟着比例算另一边
        if widthChanged && heightChanged {
            ratioName = "自由格式"
        }
        if let ratio = fixedRatioValue(), ratio > 0 {
            if widthChanged {
                hPx = (wPx / ratio).rounded()
            } else {
                wPx = (hPx * ratio).rounded()
            }
            if hPx > availH { hPx = floor(availH); wPx = (hPx * ratio).rounded() }
            if wPx > availW { wPx = floor(availW); hPx = (wPx / ratio).rounded() }
        }
        wPx = max(8, min(wPx, floor(availW)))
        hPx = max(8, min(hPx, floor(availH)))
        selRect = NSRect(x: origin.x, y: origin.y,
                         width: wPx / pxScale, height: hPx / pxScale)
        layoutToolbar()
        needsDisplay = true
    }

    override func cancelOperation(_ sender: Any?) {
        if !sizeFields.isEmpty {
            closeSizeFields()
            needsDisplay = true
            return
        }
        super.cancelOperation(sender)
    }

    /// 长图编辑的导出：从原图裁出选区，再叠标注
    private func renderImageResult() -> NSImage? {
        finishTextInput(commit: true)
        guard let cg = imageCG else { return nil }
        let r = selRect.intersection(bounds).intersection(imageRect)
        guard r.width > 2, r.height > 2 else { return nil }
        let k = imageScale
        let pw = max(1, Int((r.width * k).rounded()))
        let ph = max(1, Int((r.height * k).rounded()))
        let crop = CGRect(x: ((r.minX - imageRect.minX) * k).rounded(),
                          y: ((r.minY - imageRect.minY) * k).rounded(),
                          width: CGFloat(pw), height: CGFloat(ph))
        guard let sub = cg.cropping(to: crop) else { return nil }
        guard let ctx = CGContext(data: nil, width: pw, height: ph,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        ctx.scaleBy(x: CGFloat(pw) / r.width, y: CGFloat(ph) / r.height)
        ctx.translateBy(x: 0, y: r.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -r.minX, y: -r.minY)
        ImageDraw.upright(sub, in: r)
        AnnotationRenderer.draw(annotations, mosaicSource: mosaicSource, imageFrame: imageRect)
        NSGraphicsContext.restoreGraphicsState()
        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: r.width, height: r.height))
    }

    /// 编辑贴图时的导出：从贴图原图里裁出选区，再叠标注
    private func renderPinResult() -> NSImage? {
        finishTextInput(commit: true)
        guard let cg = pinSource else { return nil }
        let r = selRect.intersection(bounds).intersection(pinRect)
        guard r.width > 1, r.height > 1 else { return nil }
        let k = pinPixelScale
        let pw = max(1, Int((r.width * k).rounded()))
        let ph = max(1, Int((r.height * k).rounded()))
        let crop = CGRect(x: ((r.minX - pinRect.minX) * k).rounded(),
                          y: ((r.minY - pinRect.minY) * k).rounded(),
                          width: CGFloat(pw), height: CGFloat(ph))
        guard let sub = cg.cropping(to: crop) else { return nil }
        guard let ctx = CGContext(data: nil, width: pw, height: ph,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        ctx.scaleBy(x: CGFloat(pw) / r.width, y: CGFloat(ph) / r.height)
        ctx.translateBy(x: 0, y: r.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -r.minX, y: -r.minY)
        ImageDraw.upright(sub, in: r)
        AnnotationRenderer.draw(annotations, mosaicSource: mosaicSource, imageFrame: pinRect)
        NSGraphicsContext.restoreGraphicsState()
        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: r.width, height: r.height))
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
        // 只是悬停、还没开始拖的时候不弹放大镜，免得挡住要框的那块
        if mode == .selecting, startPoint == nil, selRect.width < 4, countdownLeft == 0 { return }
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
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.interpolationQuality = .none
                ctx.translateBy(x: frame.minX, y: frame.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(crop, in: CGRect(x: 0, y: 0, width: side, height: side))
                ctx.restoreGState()
            }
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

    /// 每个工具按钮的中文名（悬停提示用）
    private func label(for kind: ToolbarItem.Kind) -> String {
        switch kind {
        case .tool(let t): return t.title
        case .color(let i): return "颜色 \(i + 1)"
        case .undo: return "撤销 (⌘Z)"
        case .copy: return "复制 (⌘C)"
        case .save: return "保存 (⌘S)"
        case .pin: return "贴图 (⌘T)"
        case .close: return "关闭 (Esc)"
        }
    }

    private func drawTooltip() {
        guard let index = hoveredItem, index < toolbarItems.count else { return }
        let item = toolbarItems[index]
        let text = label(for: item.kind)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let ts = (text as NSString).size(withAttributes: attrs)
        var y = item.rect.minY - ts.height - 12
        if y < 2 { y = item.rect.maxY + 8 }
        let bg = NSRect(x: item.rect.midX - (ts.width + 16) / 2, y: y,
                        width: ts.width + 16, height: ts.height + 8)
        NSColor(srgbRed: 0.1, green: 0.11, blue: 0.13, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 5, yRadius: 5).fill()
        NSColor.white.withAlphaComponent(0.14).setStroke()
        let border = NSBezierPath(roundedRect: bg, xRadius: 5, yRadius: 5)
        border.lineWidth = 1
        border.stroke()
        (text as NSString).draw(at: NSPoint(x: bg.minX + 8, y: y + 4), withAttributes: attrs)
    }

    private func drawToolbar() {
        guard toolbarRect != .zero, !toolbarHidden else { return }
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
        drawTooltip()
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
// MARK: - 四点透视校正

extension OverlayView {

    /// 菜单里点了「四点透视校正」：等视图真正上屏后自己开起来
    fileprivate func ensureQuadStarted() {
        guard quadRequested, !quadMode else { return }
        quadRequested = false
        beginQuadMode()
    }

    fileprivate func beginQuadMode() {
        quadMode = true
        mode = .selecting
        startPoint = nil
        selRect = .zero
        cancelCountdown()
        // 注意顺序：defaultQuadPoints() 要用 hoverRect 套住悬停区域，
        // 所以必须先算四点再清 hoverRect（1.11.12 之前这里是反的，预填从来没生效过）
        quadPoints = quadPreset ?? defaultQuadPoints()
        hoverRect = nil
        quadActive = 0
        quadOutSize = Perspective.naturalSize(quad: quadPoints, scale: shot.scale)
        recreateQuadFields()
        layoutQuadBar()
        quadPreviewDirty = true
        renderQuadPreview(force: true)
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private func rectPoints(_ r: NSRect) -> [NSPoint] {
        [NSPoint(x: r.minX, y: r.minY), NSPoint(x: r.maxX, y: r.minY),
         NSPoint(x: r.maxX, y: r.maxY), NSPoint(x: r.minX, y: r.maxY)]
    }

    /// 从窗口矩形取四点时要内让的量（逻辑点）
    ///
    /// 窗口边界上通常压着 1px 描边 / 圆角抗锯齿，四点正好落在边界线时，
    /// 校正出来的图会带一圈边——往里让 1 点就干净了。
    private static let quadInsetFromWindow: CGFloat = 1

    private func defaultQuadPoints() -> [NSPoint] {
        // 先给一个规规矩矩的居中四边形，用户把四个角拖到文档四角就行
        var r = bounds.insetBy(dx: bounds.width * 0.18, dy: bounds.height * 0.16)
        if let h = hoverRect, h.width > 40, h.height > 40 {
            r = h.insetBy(dx: Self.quadInsetFromWindow, dy: Self.quadInsetFromWindow)
        }
        return rectPoints(r)
    }

    // MARK: 候选框（空格循环）

    /// 当前四点的包围盒
    private func quadPointsBox() -> NSRect {
        let xs = quadPoints.map { $0.x }, ys = quadPoints.map { $0.y }
        let l = xs.min() ?? 0, r = xs.max() ?? 0
        let t = ys.min() ?? 0, b = ys.max() ?? 0
        return NSRect(x: l, y: t, width: max(1, r - l), height: max(1, b - t))
    }

    /// 两个矩形是否“看起来是同一个”（坐标换算会带浮点误差，不能用 ==）
    private func sameRect(_ a: NSRect, _ b: NSRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5
            && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }

    /// 空格循环的三个候选框：当前悬停区域 → 光标所在屏幕 → 居中默认框（与 Windows 0.13.27 同口径）
    private func quadPresetList() -> [(rect: NSRect, name: String)] {
        var list: [(rect: NSRect, name: String)] = []
        if let h = hoverRect, h.width > 40, h.height > 40 {
            let r = h.insetBy(dx: Self.quadInsetFromWindow, dy: Self.quadInsetFromWindow)
                .intersection(bounds)
            // 悬停区域正好是整个视图时没有信息量，跳过
            if r.width > 40, r.height > 40, !sameRect(r, bounds) { list.append((r, "当前悬停区域")) }
        }
        if let sc = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            // 屏幕 frame 是左下原点全局坐标，转成这个视图的坐标（左上原点）
            let tl = convert(NSPoint(x: sc.frame.minX, y: sc.frame.maxY), from: nil)
            let r = NSRect(x: tl.x, y: tl.y, width: sc.frame.width, height: sc.frame.height)
                .intersection(bounds)
            if r.width > 40, r.height > 40, (list.first.map { !sameRect($0.rect, r) } ?? true) {
                list.append((r, "光标所在屏幕"))
            }
        }
        let inset = bounds.insetBy(dx: bounds.width * 0.18, dy: bounds.height * 0.16)
        if list.last.map({ !sameRect($0.rect, inset) }) ?? true { list.append((inset, "居中默认框")) }
        return list
    }

    /// 空格换候选框。以当前所在候选为基准做归一化映射，已经拖过的微调按比例带过去；
    /// 偏离所有候选超过 80pt 就认为已经脱离，改用四点自身包围盒为基准（形状不变、随框缩放）。
    private func cycleQuadPreset(_ dir: Int) {
        let list = quadPresetList()
        guard !list.isEmpty else { return }
        let cur = quadPointsBox()
        var nearest = 0
        var best = CGFloat.greatestFiniteMagnitude
        for (i, item) in list.enumerated() {
            let r = item.rect
            let d = abs(r.minX - cur.minX) + abs(r.minY - cur.minY)
                  + abs(r.width - cur.width) + abs(r.height - cur.height)
            if d < best { best = d; nearest = i }
        }
        let idx = ((nearest + dir) % list.count + list.count) % list.count
        let target = list[idx].rect
        let base = best < 80 ? list[nearest].rect : cur
        if base.width > 1, base.height > 1 {
            quadPoints = quadPoints.map { p in
                let u = (p.x - base.minX) / base.width
                let v = (p.y - base.minY) / base.height
                return NSPoint(x: min(max(target.minX + u * target.width, 0), bounds.width),
                               y: min(max(target.minY + v * target.height, 0), bounds.height))
            }
        } else {
            quadPoints = rectPoints(target)
        }
        quadOutSize = Perspective.naturalSize(quad: quadPoints, scale: shot.scale)
        syncQuadFields()
        quadPreviewDirty = true
        renderQuadPreview(force: true)
        needsDisplay = true
        // 气泡贴在新框下方（视图坐标 → 窗口 → 屏幕，Toast 要屏幕坐标）
        if let w = window {
            let local = NSPoint(x: target.midX, y: target.maxY + 8)
            Toast.show("候选框 \(idx + 1)/\(list.count) · \(list[idx].name)",
                       near: w.convertPoint(toScreen: convert(local, to: nil)), duration: 1.5)
        }
    }

    fileprivate func exitQuadMode() {
        quadMode = false
        quadDragIndex = nil
        quadWField?.removeFromSuperview(); quadWField = nil
        quadHField?.removeFromSuperview(); quadHField = nil
        quadPreview = nil
        needsDisplay = true
    }

    private func recreateQuadFields() {
        quadWField?.removeFromSuperview()
        quadHField?.removeFromSuperview()
        quadWField = makeQuadField(value: Int(quadOutSize.width.rounded()))
        quadHField = makeQuadField(value: Int(quadOutSize.height.rounded()))
        if let f = quadWField { addSubview(f) }
        if let f = quadHField { addSubview(f) }
    }

    private func makeQuadField(value: Int) -> NSTextField {
        let f = NSTextField(string: "\(value)")
        f.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        f.textColor = .white
        f.isBordered = false
        f.drawsBackground = true
        f.backgroundColor = NSColor.white.withAlphaComponent(0.14)
        f.focusRingType = .none
        f.alignment = .center
        f.isEditable = true
        f.target = self
        f.action = #selector(quadSizeFieldChanged)
        return f
    }

    private func layoutQuadBar() {
        let w: CGFloat = 436, h: CGFloat = 48
        let x = min(max(16, (bounds.width - w) / 2), max(16, bounds.width - w - 16))
        let y = bounds.height - h - 56
        quadBarRect = NSRect(x: x, y: y, width: w, height: h)
        var cursor = x + 12
        quadResetRect = NSRect(x: cursor, y: y + 9, width: 84, height: 30)
        cursor += 84 + 10
        quadWField?.frame = NSRect(x: cursor, y: y + 13, width: 70, height: 22)
        cursor += 70 + 22
        quadHField?.frame = NSRect(x: cursor, y: y + 13, width: 70, height: 22)
        cursor += 70 + 12
        quadOkRect = NSRect(x: cursor, y: y + 9, width: 122, height: 30)
    }

    @objc private func quadSizeFieldChanged() {
        applyQuadFields()
    }

    private func applyQuadFields() {
        let w = max(16, CGFloat(Int(quadWField?.stringValue ?? "") ?? 0))
        let h = max(16, CGFloat(Int(quadHField?.stringValue ?? "") ?? 0))
        quadOutSize = CGSize(width: w, height: h)
        quadWField?.stringValue = "\(Int(w))"
        quadHField?.stringValue = "\(Int(h))"
        renderQuadPreview(force: true)
        needsDisplay = true
    }

    private func syncQuadFields() {
        quadWField?.stringValue = "\(Int(quadOutSize.width.rounded()))"
        quadHField?.stringValue = "\(Int(quadOutSize.height.rounded()))"
    }

    // MARK: 交互

    fileprivate func quadMouseDown(at p: NSPoint) {
        if quadResetRect.contains(p) { resetQuadPoints(); return }
        if quadOkRect.contains(p) { commitPerspective(); return }
        if quadBarRect.contains(p) { return }
        // 离哪个角最近就抓哪个（半径放宽到 22pt，比画出来的圆大一圈，好抓）
        var best: (Int, CGFloat)?
        for (i, q) in quadPoints.enumerated() {
            let d = hypot(p.x - q.x, p.y - q.y)
            if d <= 22, best == nil || d < best!.1 { best = (i, d) }
        }
        if let b = best {
            quadDragIndex = b.0
            quadActive = b.0
            Log.write("四点：按住角点 \(b.0 + 1) at \(Int(p.x)),\(Int(p.y))")
            needsDisplay = true
            return
        }
        // 点在四边形里（含边线附近）：整体拖动这个四边形
        if quadPathContains(p) || distanceToQuadEdge(p) <= 10 {
            quadMoveFrom = (p, quadPoints)
            NSCursor.closedHand.set()
            Log.write("四点：整体拖动，从 \(Int(p.x)),\(Int(p.y))")
            return
        }
        Log.write("四点：点了空白 \(Int(p.x)),\(Int(p.y))")
    }

    /// 点是否落在四边形内部
    private func quadPathContains(_ p: NSPoint) -> Bool {
        var inside = false
        var j = 3
        for i in 0..<4 {
            let a = quadPoints[i], b = quadPoints[j]
            if (a.y > p.y) != (b.y > p.y),
               p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x {
                inside.toggle()
            }
            j = i
        }
        return inside
    }

    /// 点到四条边的最近距离
    private func distanceToQuadEdge(_ p: NSPoint) -> CGFloat {
        var best = CGFloat.greatestFiniteMagnitude
        for i in 0..<4 {
            let a = quadPoints[i], b = quadPoints[(i + 1) % 4]
            let dx = b.x - a.x, dy = b.y - a.y
            let len2 = dx * dx + dy * dy
            var t: CGFloat = 0
            if len2 > 0.001 { t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) }
            let q = NSPoint(x: a.x + dx * t, y: a.y + dy * t)
            best = min(best, hypot(p.x - q.x, p.y - q.y))
        }
        return best
    }

    fileprivate func updateQuadCursor(at p: NSPoint) {
        if quadMoveFrom != nil { return }
        let near = quadPoints.contains { hypot(p.x - $0.x, p.y - $0.y) <= 22 }
        if near || quadPathContains(p) { NSCursor.openHand.set() } else { NSCursor.crosshair.set() }
    }

    private func moveQuadPoint(_ i: Int, to p: NSPoint) {
        guard quadPoints.indices.contains(i) else { return }
        let q = NSPoint(x: min(max(0, p.x), bounds.width), y: min(max(0, p.y), bounds.height))
        quadPoints[i] = q
        // 用户没手动改过分辨率时，尺寸跟着四边形走
        quadOutSize = Perspective.naturalSize(quad: quadPoints, scale: shot.scale)
        syncQuadFields()
        quadPreviewDirty = true
        renderQuadPreview(force: false)
        needsDisplay = true
    }

    private func resetQuadPoints() {
        quadPoints = defaultQuadPoints()
        quadActive = 0
        quadOutSize = Perspective.naturalSize(quad: quadPoints, scale: shot.scale)
        syncQuadFields()
        renderQuadPreview(force: true)
        needsDisplay = true
    }

    fileprivate func quadKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 正在输入分辨率：回车交给输入框自己处理
        if let f = window?.firstResponder as? NSTextField, f === quadWField || f === quadHField {
            if event.keyCode == 53 { window?.makeFirstResponder(self); return true }
            return false
        }
        switch event.keyCode {
        case 53: // Esc
            if quadMode { exitQuadMode(); return true }
            return false
        case 36, 76: // 回车
            commitPerspective()
            return true
        case 48: // 空格：换候选框（Shift+空格反向）
            cycleQuadPreset(mods.contains(.shift) ? -1 : 1)
            return true
        case 49: // Tab：换角点
            quadActive = (quadActive + 1) % 4
            needsDisplay = true
            return true
        case 123, 124, 125, 126: // ← → ↓ ↑
            let step: CGFloat = mods.contains(.shift) ? 10 : 1
            var q = quadPoints[quadActive]
            switch event.keyCode {
            case 123: q.x -= step
            case 124: q.x += step
            case 125: q.y += step
            default: q.y -= step
            }
            moveQuadPoint(quadActive, to: q)
            return true
        default:
            break
        }
        if let ch = event.charactersIgnoringModifiers?.lowercased() {
            if ch == "r" { resetQuadPoints(); return true }
            if let n = Int(ch), n >= 1, n <= 4 { quadActive = n - 1; needsDisplay = true; return true }
        }
        return false
    }

    // MARK: 出图

    fileprivate func commitPerspective() {
        applyQuadFields()
        let quadPx = quadPoints.map { CGPoint(x: $0.x * shot.scale, y: $0.y * shot.scale) }
        let outSize = CGSize(width: max(16, quadOutSize.width.rounded()),
                             height: max(16, quadOutSize.height.rounded()))
        guard let cg = Perspective.warp(cg: shot.cg, quad: quadPx, outSize: outSize) else {
            Toast.show("这个四点框出来没有面积，挪一下角点再试")
            return
        }
        // 100% 大小：像素 ÷ 屏幕倍率 = 点数，贴回屏幕跟原区域一样大
        let img = NSImage(cgImage: cg,
                          size: NSSize(width: CGFloat(cg.width) / shot.scale,
                                       height: CGFloat(cg.height) / shot.scale))
        let screen = shot.screen
        let historyURL = History.add(img)
        // 贴到原来四边形的位置（包围盒左上角）
        var box = quadPoints[0]
        for q in quadPoints.dropFirst() {
            box.x = min(box.x, q.x); box.y = min(box.y, q.y)
        }
        var boxMax = quadPoints[0]
        for q in quadPoints.dropFirst() {
            boxMax.x = max(boxMax.x, q.x); boxMax.y = max(boxMax.y, q.y)
        }
        let frame = screen.frame
        let origin = NSPoint(x: frame.minX + box.x, y: frame.maxY - boxMax.y)
        exitQuadMode()
        controller.finish(message: nil)
        // 校完直接成为一张可标注的贴图：不再套遮罩、不再给尺寸角标
        DispatchQueue.main.async {
            let pin = PinManager.pin(image: img, at: origin, screen: screen, history: historyURL)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                CaptureController.shared.editPin(pin)
            }
        }
    }

    private func renderQuadPreview(force: Bool) {
        if !force, Date().timeIntervalSince(quadPreviewAt) < 0.08 { return }
        quadPreviewAt = Date()
        let quadPx = quadPoints.map { CGPoint(x: $0.x * shot.scale, y: $0.y * shot.scale) }
        let boxW: CGFloat = 340, boxH: CGFloat = 240
        let k = min(boxW / max(1, quadOutSize.width), boxH / max(1, quadOutSize.height), 1)
        let pw = max(16, (quadOutSize.width * k).rounded())
        let ph = max(16, (quadOutSize.height * k).rounded())
        guard let cg = Perspective.warp(cg: shot.cg, quad: quadPx,
                                       outSize: CGSize(width: pw, height: ph)) else {
            quadPreview = nil
            return
        }
        quadPreview = NSImage(cgImage: cg, size: NSSize(width: pw, height: ph))
        quadPreviewDirty = false
    }

    // MARK: 绘制

    fileprivate func drawQuadMode() {
        guard let ctx = NSGraphicsContext.current else { return }
        ctx.imageInterpolation = .high

        let path = NSBezierPath()
        path.move(to: quadPoints[0])
        for q in quadPoints.dropFirst() { path.line(to: q) }
        path.close()
        path.lineJoinStyle = .round

        // 背景保留（压暗），四边形里按原样显示截图，方便对着下面的窗口找边
        ImageDraw.upright(shot.cg, in: bounds)
        let mask = NSBezierPath(rect: bounds)
        mask.append(path.reversed)
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.45).setFill()
        mask.fill()

        // 四边形边线
        NSColor.systemPurple.setStroke()
        path.lineWidth = 2
        path.stroke()
        // 四条边都描一遍虚线，方便看斜边
        path.setLineDash([5, 4], count: 2, phase: 0)
        NSColor.white.withAlphaComponent(0.55).setStroke()
        path.lineWidth = 1
        path.stroke()

        // 预览面板先画：四个角的手柄永远盖在它上面，不会被缩略图吃掉
        drawQuadPreviewPanel()

        // 四个角的手柄
        for (i, q) in quadPoints.enumerated() {
            let selected = i == quadActive
            let r: CGFloat = selected ? 9 : 7
            let circle = NSBezierPath(ovalIn: NSRect(x: q.x - r, y: q.y - r, width: r * 2, height: r * 2))
            (selected ? NSColor.systemPurple : NSColor.white).setFill()
            circle.fill()
            NSColor.black.withAlphaComponent(0.35).setStroke()
            circle.lineWidth = 1
            circle.stroke()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold),
                .foregroundColor: selected ? NSColor.white : NSColor.black
            ]
            let s = "\(i + 1)" as NSString
            let ts = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: q.x - ts.width / 2, y: q.y - ts.height / 2), withAttributes: attrs)
            // 角点名字：白字压在浅色截图上看不见，先垫一层半透明黑影再画白字
            let nameFont = NSFont.systemFont(ofSize: 10, weight: .medium)
            let nameAttrs: [NSAttributedString.Key: Any] = [
                .font: nameFont,
                .foregroundColor: NSColor.white.withAlphaComponent(0.95)
            ]
            let nameShadow: [NSAttributedString.Key: Any] = [
                .font: nameFont,
                .foregroundColor: NSColor.black.withAlphaComponent(0.65)
            ]
            let label = Perspective.Corner.allCases[i].label as NSString
            let ls = label.size(withAttributes: nameAttrs)
            let lp = NSPoint(x: q.x + r + 4, y: q.y - ls.height / 2)
            // 四向 1px 黑边（比单向右下位移更像描边），浅底深底都读得出
            for d in [NSPoint(x: 1, y: 0), NSPoint(x: -1, y: 0),
                      NSPoint(x: 0, y: 1), NSPoint(x: 0, y: -1)] {
                label.draw(at: NSPoint(x: lp.x + d.x, y: lp.y + d.y), withAttributes: nameShadow)
            }
            label.draw(at: lp, withAttributes: nameAttrs)
        }

        drawQuadBar()
        drawQuadHint()
    }

    /// 预览面板尺寸（跟着当前输出比例走）
    private func quadPanelSize() -> NSSize {
        guard let pv = quadPreview else { return .zero }
        return NSSize(width: pv.size.width + 20, height: pv.size.height + 20 + 18)
    }

    private func quadPanelDistance(_ p: NSPoint, _ r: NSRect) -> CGFloat {
        let dx = max(max(r.minX - p.x, 0), p.x - r.maxX)
        let dy = max(max(r.minY - p.y, 0), p.y - r.maxY)
        return sqrt(dx * dx + dy * dy)
    }

    /// 预览面板该放哪个角：默认右上；只要有角点被它压住，就换到离四个角点最远的那个角
    /// （顺序按 右上 → 左上 → 左下 → 右下，平分时优先前面的）
    private func quadPanelRect() -> NSRect {
        let s = quadPanelSize()
        guard s.width > 1, s.height > 1 else { return .zero }
        let m: CGFloat = 20
        let origins = [
            NSPoint(x: bounds.width - s.width - m, y: m),
            NSPoint(x: m, y: m),
            NSPoint(x: m, y: bounds.height - s.height - m),
            NSPoint(x: bounds.width - s.width - m, y: bounds.height - s.height - m)
        ]
        var best = NSRect(origin: origins[0], size: s)
        var bestScore = -CGFloat.greatestFiniteMagnitude
        for (i, o) in origins.enumerated() {
            let r = NSRect(origin: o, size: s)
            guard r.minX >= -1, r.minY >= -1,
                  r.maxX <= bounds.width + 1, r.maxY <= bounds.height + 1 else { continue }
            var score = CGFloat.greatestFiniteMagnitude
            for q in quadPoints { score = min(score, quadPanelDistance(q, r)) }
            // 和底部/顶部的操作条打架也要扣分，宁可放到对角
            if quadBarRect != .zero, r.intersects(quadBarRect.insetBy(dx: -8, dy: -8)) { score -= 400 }
            score -= CGFloat(i) * 0.5
            if score > bestScore { bestScore = score; best = r }
        }
        return best
    }

    private func drawQuadPreviewPanel() {
        guard let pv = quadPreview else { return }
        let pad: CGFloat = 10
        let capH: CGFloat = 18
        let panel = quadPanelRect()
        guard panel.width > 1 else { return }
        // 正在拖某个角、而那个角还是被面板压着：面板半透明，别把角点盖死
        var faded = false
        let watch = quadDragIndex.map { [$0] } ?? Array(quadPoints.indices)
        for i in watch {
            let q = quadPoints[i]
            if panel.insetBy(dx: -14, dy: -14).contains(q) { faded = true }
        }
        let card = NSBezierPath(roundedRect: panel, xRadius: 10, yRadius: 10)
        NSColor.black.withAlphaComponent(faded ? 0.26 : 0.72).setFill()
        card.fill()
        NSColor.white.withAlphaComponent(faded ? 0.10 : 0.16).setStroke()
        card.lineWidth = 1
        card.stroke()
        ImageDraw.upright(pv, in: NSRect(x: panel.minX + pad, y: panel.minY + pad + capH,
                                        width: pv.size.width, height: pv.size.height))
        let text = "校正预览 · \(Int(quadOutSize.width.rounded())) × \(Int(quadOutSize.height.rounded()))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(faded ? 0.55 : 0.9)
        ]
        (text as NSString).draw(at: NSPoint(x: panel.minX + pad, y: panel.minY + 4), withAttributes: attrs)
    }

    private func drawQuadBar() {
        let bg = NSBezierPath(roundedRect: quadBarRect, xRadius: 12, yRadius: 12)
        NSColor.black.withAlphaComponent(0.78).setFill()
        bg.fill()

        func button(_ r: NSRect, _ title: String, accent: Bool) {
            let p = NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8)
            (accent ? NSColor.systemPurple : NSColor.white.withAlphaComponent(0.14)).setFill()
            p.fill()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let s = title as NSString
            let ts = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: r.midX - ts.width / 2, y: r.midY - ts.height / 2), withAttributes: attrs)
        }
        button(quadResetRect, "重选四点", accent: false)
        button(quadOkRect, "校正并编辑 ⏎", accent: true)

        // 两个输入框之间的 ×
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.7)
        ]
        if let wf = quadWField, let hf = quadHField {
            let mid = (wf.frame.maxX + hf.frame.minX) / 2
            ("×" as NSString).draw(at: NSPoint(x: mid - 4, y: quadBarRect.minY + 16), withAttributes: attrs)
        }
    }

    private func drawQuadHint() {
        let text = "拖 4 个角对齐要拉直的四角 · 拖四边形内部可整体移动 · Tab/1-4 换点 · 方向键微调 · 空格换候选框 · R 重选 · ⏎ 校正 · Esc 退出"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92)
        ]
        let ts = (text as NSString).size(withAttributes: attrs)
        let r = NSRect(x: (bounds.width - ts.width - 24) / 2, y: 16, width: ts.width + 24, height: ts.height + 12)
        let p = NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8)
        NSColor.black.withAlphaComponent(0.6).setFill()
        p.fill()
        (text as NSString).draw(at: NSPoint(x: r.minX + 12, y: r.minY + 6), withAttributes: attrs)
    }
}

extension OverlayView {
    /// 自检：候选框列表（名字 + 矩形），子串与 Windows 侧一致
    func testQuadPresets() -> [(String, NSRect)] { quadPresetList().map { ($0.name, $0.rect) } }

    func testSetHoverRect(_ r: NSRect) { hoverRect = r; needsDisplay = true }

    func testCycleQuadPreset(_ d: Int) { cycleQuadPreset(d) }

    func testQuadPoints() -> [NSPoint] { quadPoints }

    func testNudgeFirstPoint(dx: CGFloat, dy: CGFloat) {
        quadPoints[0] = NSPoint(x: quadPoints[0].x + dx, y: quadPoints[0].y + dy)
        needsDisplay = true
    }

    /// 调试：按外部给的点重新开一次四点模式
    func testRestartQuad() {
        exitQuadMode()
        beginQuadMode()
    }

    func testSetQuadSize(_ s: CGSize) {
        quadWField?.stringValue = "\(Int(s.width))"
        quadHField?.stringValue = "\(Int(s.height))"
        applyQuadFields()
    }

    func testCommitQuad() {
        guard quadMode else { return }
        commitPerspective()
    }
}
