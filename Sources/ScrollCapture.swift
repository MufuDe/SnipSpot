import AppKit

/// 滚动捕获：定时抓取选定区域，按内容位移把新露出的部分拼到长图下面。
final class ScrollSession {

    static var current: ScrollSession?

    private let screen: NSScreen
    private let rect: NSRect              // 屏幕内坐标，左上原点
    private var timer: Timer?
    private var hud: ScrollHUDWindow?
    private var stopped = false

    private var width = 0
    private var height = 0
    private var scale: CGFloat = 1
    private var composite: [UInt8] = []    // RGBA，逐段往下接
    private var prevGray: [UInt8] = []
    private var rowsAdded = 0
    private var emptyTicks = 0
    private let maxRows = 16000
    /// 有辅助功能权限时自己发滚轮事件；没有就退化成“用户手动滚、程序负责拼接”
    private var autoScroll = false
    private var dumpIndex = 0
    /// 拼接完成后交给上层的回调：把长图丢进编辑器
    var onImage: ((NSImage, NSScreen) -> Void)?

    init(screen: NSScreen, rect: NSRect) {
        self.screen = screen
        self.rect = rect
    }

    // MARK: - 生命周期

    /// 辅助功能授权状态（自动滚屏必需）
    static var accessibilityGranted: Bool { AXIsProcessTrusted() }

    /// 弹出系统授权框；返回值只表示调用当时的授权状态
    @discardableResult
    static func requestAccessibility() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    func start() {
        ScrollSession.current = self
        autoScroll = ScrollSession.accessibilityGranted
        if !autoScroll {
            // 没有权限就提示一次去开启，同时明确告诉用户可以手动滚
            if !UserDefaults.standard.bool(forKey: "shownScrollAXPrompt") {
                UserDefaults.standard.set(true, forKey: "shownScrollAXPrompt")
                ScrollSession.requestAccessibility()
            }
        }
        hud = ScrollHUDWindow(text: autoScroll
                              ? "滚动捕获中：正在自动滚动，按 Esc 或点“完成”结束"
                              : "滚动捕获中：请用触控板/滚轮向下滚动内容，按 Esc 或点“完成”结束")
        hud?.onFinish = { [weak self] in self?.finish() }
        hud?.onCancel = { [weak self] in self?.cancel() }
        hud?.show(on: screen, avoiding: rect)
        // 先抓一帧打底
        if let f = grab() {
            width = f.w; height = f.h
            composite = f.rgba
            prevGray = f.gray
        }
        guard width > 0 else { cancel(); return }
        if autoScroll {
            warpCursorIntoRegion()
            timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
                self?.step()
            }
        } else {
            timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
                self?.tick()
            }
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    /// 每轮：先模拟滚轮，等页面动完再抓一帧比对
    private func step() {
        guard !stopped else { return }
        postScroll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            self?.tick()
        }
    }

    private func postScroll() {
        guard ScrollSession.current === self, autoScroll else { return }
        // 每一轮都重新对准选区中心，保证滚轮事件落在这个框里
        warpCursorIntoRegion()
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line,
                               wheelCount: 1, wheel1: -6, wheel2: 0, wheel3: 0) else { return }
        ev.post(tap: .cghidEventTap)
    }

    /// 把鼠标挪进选区，滚轮事件才会落到正确的窗口上
    private func warpCursorIntoRegion() {
        guard let main = NSScreen.screens.first else { return }
        let cocoa = NSPoint(x: screen.frame.minX + rect.midX,
                            y: screen.frame.maxY - rect.midY)
        CGWarpMouseCursorPosition(CGPoint(x: cocoa.x, y: main.frame.height - cocoa.y))
    }

    private func tick() {
        guard !stopped, let f = grab(), f.w == width, f.h == height else { return }
        defer { prevGray = f.gray }
        guard !prevGray.isEmpty else { return }
        if ProcessInfo.processInfo.environment["SNIPSPOT_DUMP"] != nil, dumpIndex < 4 {
            let path = "/tmp/fr\(dumpIndex).raw"
            var out = Data()
            out.append(contentsOf: withUnsafeBytes(of: Int32(width).littleEndian) { Array($0) })
            out.append(contentsOf: withUnsafeBytes(of: Int32(height).littleEndian) { Array($0) })
            out.append(Data(f.rgba))
            try? out.write(to: URL(fileURLWithPath: path))
            dumpIndex += 1
        }
        if ProcessInfo.processInfo.environment["SNIPSPOT_TRACE"] != nil {
            let d0 = shift(prev: prevGray, cur: f.gray)
            let c = d0.map { ScrollSession.shiftConfidence(prev: prevGray, cur: f.gray,
                                                           width: width, height: height, d: $0) } ?? -1
            let line = "tick d=\(String(describing: d0)) conf=\(String(format: "%.2f", c)) rows=\(rowsAdded)\n"
            if let h2 = FileHandle(forWritingAtPath: "/tmp/scrolltrace.log") {
                h2.seekToEndOfFile(); h2.write(line.data(using: .utf8)!); h2.closeFile()
            } else { try? line.write(toFile: "/tmp/scrolltrace.log", atomically: true, encoding: .utf8) }
        }
        guard let d = shift(prev: prevGray, cur: f.gray), d > 2,
              ScrollSession.shiftConfidence(prev: prevGray, cur: f.gray,
                                            width: width, height: height, d: d) > 0.55 else {
            emptyTicks += 1
            // 自动模式：连续 4 轮（约 2.4s）没动就当作到底；手动模式宽限到 10 轮（约 4s）
            if emptyTicks >= (autoScroll ? 4 : 10) { finish() }
            return
        }
        emptyTicks = 0
        let totalRows = composite.count / (width * 4)
        if totalRows + d > maxRows { finish(); return }
        let start = (height - d) * width * 4
        composite.append(contentsOf: f.rgba[start...])
        rowsAdded += d
    }

    func finish() {
        guard !stopped else { return }
        stopped = true
        timer?.invalidate(); timer = nil
        hud?.close(); hud = nil
        ScrollSession.current = nil
        guard let cg = makeImage() else {
            Toast.show("没有抓到内容")
            return
        }
        let img = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale,
                                                    height: CGFloat(cg.height) / scale))
        History.add(img)
        NSSound(named: "Tink")?.play()
        Toast.show("滚动截屏完成：\(cg.width)×\(cg.height) 像素，进入编辑")
        onImage?(img, screen)
    }

    func cancel() {
        guard !stopped else { return }
        stopped = true
        timer?.invalidate(); timer = nil
        hud?.close(); hud = nil
        ScrollSession.current = nil
    }

    // MARK: - 抓图与拼接

    private struct Frame {
        let rgba: [UInt8]
        let gray: [UInt8]
        let w: Int
        let h: Int
    }

    private func grab() -> Frame? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let full = CGDisplayCreateImage(CGDirectDisplayID(num.uint32Value)) else { return nil }
        scale = CGFloat(full.width) / max(1, screen.frame.width)
        let crop = CGRect(x: (rect.minX * scale).rounded(),
                          y: (rect.minY * scale).rounded(),
                          width: (rect.width * scale).rounded(),
                          height: (rect.height * scale).rounded()).integral
        guard crop.width > 8, crop.height > 8, let sub = full.cropping(to: crop) else { return nil }
        let w = sub.width, h = sub.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(sub, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var gray = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let r = Int(rgba[i * 4]), g = Int(rgba[i * 4 + 1]), b = Int(rgba[i * 4 + 2])
            gray[i] = UInt8((r * 3 + g * 6 + b) / 10)
        }
        return Frame(rgba: rgba, gray: gray, w: w, h: h)
    }

    private func shift(prev: [UInt8], cur: [UInt8]) -> Int? {
        ScrollSession.estimateShift(prev: prev, cur: cur, width: width, height: height)
    }

    /// 找 cur 相对 prev 向上滚动了多少像素：cur[y] ≈ prev[y+d]
    /// 只拿“有内容”的行做匹配——整行纯色的行对位移没有信息量，
    /// 拿它们参与打分会让所有 d 都得到 0 分，从而误判成 3 像素的小位移。
    static func estimateShift(prev: [UInt8], cur: [UInt8], width w: Int, height h: Int) -> Int? {
        let maxSearch = h - 24
        guard maxSearch > 6, prev.count >= w * h, cur.count >= w * h else { return nil }
        let stepX = max(1, w / 160)

        var rows: [Int] = []
        var y = 0
        while y < h {
            var tex = 0
            var n = 0
            var x = stepX
            while x < w {
                tex += abs(Int(prev[y * w + x]) - Int(prev[y * w + x - stepX]))
                n += 1
                x += stepX
            }
            if n > 0, tex / n > 2 { rows.append(y) }
            y += 2
        }
        guard rows.count >= 6 else { return nil }

        var best = -1
        var bestScore = Double.greatestFiniteMagnitude
        var scores: [Double] = []
        var fullCount = 0
        for d in 2...maxSearch {
            var sum = 0
            var count = 0
            for y in rows {
                let y2 = y + d
                if y2 >= h { break }
                var x = 0
                while x < w {
                    sum += abs(Int(cur[y * w + x]) - Int(prev[y2 * w + x]))
                    count += 1
                    x += stepX
                }
            }
            guard count > 0 else { break }
            // 位移越大参与比对的像素越少，太少就没有统计意义了
            if d == 2 { fullCount = count }
            if count < fullCount * 2 / 5 { break }
            let score = Double(sum) / Double(count)
            scores.append(score)
            if score < bestScore - 0.0001 {
                bestScore = score
                best = d
            }
        }
        guard best > 0, bestScore < 8 else { return nil }
        // 内容高度重复（表格、等距文本行）时，好几个 d 都能对得很齐：
        // 这时宁可不拼也不能拼错，直接当作“没动”
        if let second = scores.enumerated()
            .filter({ abs($0.offset + 2 - best) > 4 })
            .map({ $0.element })
            .min(), second - bestScore < 1.0 {
            return nil
        }
        return best
    }

    /// 位移候选的置信度：命中像素占比。用于挡住“整页留白”这种不可判定的帧
    static func shiftConfidence(prev: [UInt8], cur: [UInt8], width w: Int, height h: Int,
                                d: Int) -> Double {
        guard d > 0, d < h else { return 0 }
        let stepX = max(1, w / 160)
        var hit = 0
        var total = 0
        var y = 0
        while y + d < h {
            var x = 0
            while x < w {
                if abs(Int(cur[y * w + x]) - Int(prev[(y + d) * w + x])) <= 6 { hit += 1 }
                total += 1
                x += stepX
            }
            y += 4
        }
        return total == 0 ? 0 : Double(hit) / Double(total)
    }

    private func makeImage() -> CGImage? {
        let totalRows = composite.count / (width * 4)
        guard totalRows > 0 else { return nil }
        let data = Data(composite)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: totalRows,
                       bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }
}

/// 滚动捕获的小浮窗
final class ScrollHUDWindow: NSWindow {

    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?

    init(text: String) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium)]
        let need = (text as NSString).size(withAttributes: attrs).width + 180
        let w: CGFloat = max(460, min(need, 760)), h: CGFloat = 56
        super.init(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                   styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = ScrollHUDView(text: text, size: NSSize(width: w, height: h))
        view.onFinish = { [weak self] in self?.onFinish?() }
        view.onCancel = { [weak self] in self?.onCancel?() }
        contentView = view
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func show(on screen: NSScreen, avoiding rect: NSRect) {
        let f = screen.frame
        // 优先放在选区下面，放不下就放上面，避免浮窗被一起截进长图
        let rectTop = f.maxY - rect.minY      // 选区上沿（Cocoa 坐标）
        let rectBottom = f.maxY - rect.maxY   // 选区下沿
        var y = rectBottom - frame.height - 10
        if y < f.minY + 10 { y = rectTop + 10 }
        if y + frame.height > f.maxY - 16 { y = f.maxY - frame.height - 16 }
        var x = f.minX + rect.midX - frame.width / 2
        x = max(f.minX + 12, min(x, f.maxX - frame.width - 12))
        setFrameOrigin(NSPoint(x: x, y: y))
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        makeKeyAndOrderFront(nil)
        makeFirstResponder(contentView)
    }
}

private final class ScrollHUDView: NSView {

    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?
    private let text: String
    private var finishRect: NSRect = .zero
    private var cancelRect: NSRect = .zero

    init(text: String, size: NSSize) {
        self.text = text
        super.init(frame: NSRect(origin: .zero, size: size))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.94).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.12).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        (text as NSString).draw(at: NSPoint(x: 16, y: 20), withAttributes: attrs)

        cancelRect = NSRect(x: bounds.width - 148, y: 14, width: 66, height: 28)
        finishRect = NSRect(x: bounds.width - 76, y: 14, width: 62, height: 28)
        drawButton(cancelRect, title: "取消", filled: false)
        drawButton(finishRect, title: "完成", filled: true)
    }

    private func drawButton(_ r: NSRect, title: String, filled: Bool) {
        let p = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        if filled {
            NSColor.controlAccentColor.setFill()
            p.fill()
        } else {
            NSColor.white.withAlphaComponent(0.12).setFill()
            p.fill()
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2),
                                 withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if finishRect.contains(p) { onFinish?(); return }
        if cancelRect.contains(p) { onCancel?() }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?(); return }   // Esc
        if event.keyCode == 36 || event.keyCode == 76 { onFinish?(); return } // Enter
        super.keyDown(with: event)
    }
}