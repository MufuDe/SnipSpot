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
    private let maxRows = 16000

    init(screen: NSScreen, rect: NSRect) {
        self.screen = screen
        self.rect = rect
    }

    // MARK: - 生命周期

    func start() {
        ScrollSession.current = self
        hud = ScrollHUDWindow(text: "滚动捕获中：滚动页面，按 Esc 或点“完成”结束")
        hud?.onFinish = { [weak self] in self?.finish() }
        hud?.onCancel = { [weak self] in self?.cancel() }
        hud?.show(on: screen)
        // 先抓一帧打底
        if let f = grab() {
            width = f.w; height = f.h
            composite = f.rgba
            prevGray = f.gray
        }
        guard width > 0 else { cancel(); return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func tick() {
        guard !stopped, let f = grab(), f.w == width, f.h == height else { return }
        defer { prevGray = f.gray }
        guard !prevGray.isEmpty else { return }
        guard let d = shift(prev: prevGray, cur: f.gray), d > 2 else { return }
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
        guard rowsAdded > 4, let cg = makeImage() else {
            Toast.show("没检测到滚动，未生成图片")
            return
        }
        let img = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale,
                                                    height: CGFloat(cg.height) / scale))
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([img])
        History.add(img)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let url = folder.appendingPathComponent("SnipSpot-scroll-\(fmt.string(from: Date())).png")
        let rep = NSBitmapImageRep(cgImage: cg)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: url)
        }
        NSSound(named: "Tink")?.play()
        Toast.show("滚动截屏已复制并保存：\(cg.width)×\(cg.height)")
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
    static func estimateShift(prev: [UInt8], cur: [UInt8], width w: Int, height h: Int) -> Int? {
        let maxSearch = min(h - 16, Int(Double(h) * 0.85))
        guard maxSearch > 6 else { return nil }
        let band = min(150, h / 2)
        let stepX = max(1, w / 120)
        var best = -1
        var bestScore = Double.greatestFiniteMagnitude
        for d in 3...maxSearch {
            var sum = 0
            var count = 0
            var y = 0
            while y < band && y + d < h {
                var x = 0
                while x < w {
                    sum += abs(Int(cur[y * w + x]) - Int(prev[(y + d) * w + x]))
                    count += 1
                    x += stepX
                }
                y += 3
            }
            guard count > 0 else { break }
            let score = Double(sum) / Double(count)
            if score < bestScore { bestScore = score; best = d }
        }
        guard best > 0, bestScore < 10 else { return nil }
        return best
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
        let w: CGFloat = 460, h: CGFloat = 56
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

    func show(on screen: NSScreen) {
        let f = screen.visibleFrame
        setFrameOrigin(NSPoint(x: f.midX - frame.width / 2, y: f.maxY - frame.height - 24))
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