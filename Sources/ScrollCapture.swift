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
    /// 每轮发多少像素的滚轮量，按实际测到的位移自适应调整
    private var scrollAmount: Int32 = 240
    /// 滚动条比例（AX）：纯文本这种"每行一样高、图像比对天然有歧义"的内容靠它兜底
    private var prevFraction: Double?
    /// 1 个滚动条比例对应多少像素，跑第一轮就标定出来
    private var pixelsPerFraction: Double = 0
    /// 最近一次成功拼接时对应的滚动条比例，收尾时用它补上最后一小段
    private var fractionAtLastAppend: Double?
    /// 滚动条比例标定了两次以上、且结果一致，才敢拿它当尺子
    private var fractionCalibrations = 0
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

    /// 读光标处滚动区域的纵向滚动条比例（0~1），用来探明应用一次滚轮事件到底滚了多少
    static func scrollFraction(at p: NSPoint) -> Double? {
        // 1) 直接命中测试（没有覆盖层挡着时最快、最准）
        if let v = fractionByHitTest(at: p) { return v }
        // 2) 覆盖层是全屏的，AX 命中会返回我们自己；这时按“点下面那一层是哪个窗口”去找
        return fractionByWindowScan(at: p)
    }

    private static func valueOfVerticalBar(in el: AXUIElement, depth: Int) -> Double? {
        var barRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXVerticalScrollBarAttribute as CFString,
                                         &barRef) == .success, let bar = barRef {
            var vRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(bar as! AXUIElement,
                                             kAXValueAttribute as CFString, &vRef) == .success,
               let v = vRef as? NSNumber {
                return v.doubleValue
            }
        }
        return nil
    }

    private static func fractionByHitTest(at p: NSPoint) -> Double? {
        let sys = AXUIElementCreateSystemWide()
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success,
              let start = el else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(start, &pid)
        if pid == getpid() { return nil }   // 命中到我们自己的覆盖层，交给窗口扫描
        var cur = start
        for _ in 0..<12 {
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(cur, kAXRoleAttribute as CFString, &roleRef)
            if (roleRef as? String) == "AXScrollArea", let v = valueOfVerticalBar(in: cur, depth: 0) {
                return v
            }
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(cur, kAXParentAttribute as CFString, &parentRef) == .success,
               let par = parentRef {
                cur = par as! AXUIElement
            } else { break }
        }
        return nil
    }

    /// 点下面那一层是哪个 App 的哪个窗口，直接从那个窗口的 AX 树里找滚动区域
    private static func fractionByWindowScan(at p: NSPoint) -> Double? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pidN = info[kCGWindowOwnerPID as String] as? Int32, pidN != getpid() else { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"] else { continue }
            guard x <= p.x, p.x <= x + w, y <= p.y, p.y <= y + h else { continue }
            let app = AXUIElementCreateApplication(pidN)
            AXUIElementSetMessagingTimeout(app, 0.5)
            var winsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef) == .success,
                  let wins = winsRef as? [AXUIElement] else { continue }
            // 找到和这个窗口位置尺寸对得上的 AX 窗口
            for win in wins {
                var posRef: CFTypeRef?, sizeRef: CFTypeRef?
                AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef)
                AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef)
                var pos = CGPoint.zero, size = CGSize.zero
                if let posRef { AXValueGetValue(posRef as! AXValue, .cgPoint, &pos) }
                if let sizeRef { AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) }
                guard abs(pos.x - x) < 6, abs(pos.y - y) < 6, abs(size.width - w) < 6 else { continue }
                if let v = firstScrollAreaValue(in: win, at: p, budget: 600) { return v }
                // 这个窗口里没滚动区域，继续看下一个（可能是别的 App 的窗口）
            }
        }
        return nil
    }

    private static func firstScrollAreaValue(in el: AXUIElement, at p: NSPoint, budget: Int) -> Double? {
        var left = budget
        var stack: [AXUIElement] = [el]
        while let cur = stack.popLast(), left > 0 {
            left -= 1
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(cur, kAXRoleAttribute as CFString, &roleRef)
            if (roleRef as? String) == "AXScrollArea" {
                var posRef: CFTypeRef?, sizeRef: CFTypeRef?
                AXUIElementCopyAttributeValue(cur, kAXPositionAttribute as CFString, &posRef)
                AXUIElementCopyAttributeValue(cur, kAXSizeAttribute as CFString, &sizeRef)
                var pos = CGPoint.zero, size = CGSize.zero
                if let posRef { AXValueGetValue(posRef as! AXValue, .cgPoint, &pos) }
                if let sizeRef { AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) }
                let inside = pos.x <= p.x && p.x <= pos.x + size.width
                    && pos.y <= p.y && p.y <= pos.y + size.height
                if inside, let v = valueOfVerticalBar(in: cur, depth: 0) { return v }
            }
            var kidsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(cur, kAXChildrenAttribute as CFString, &kidsRef) == .success,
               let kids = kidsRef as? [AXUIElement] {
                stack.append(contentsOf: kids)
            }
        }
        return nil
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
        prevFraction = ScrollSession.scrollFraction(at: anchorPoint)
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
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                               wheelCount: 1, wheel1: -scrollAmount, wheel2: 0, wheel3: 0) else { return }
        ev.post(tap: .cghidEventTap)
    }

    /// 选区中心（屏幕左上原点），AX 查询和滚轮都对准这里
    private var anchorPoint: NSPoint {
        NSPoint(x: screen.frame.minX + rect.midX, y: screen.frame.minY + rect.midY)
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
        // 除了图像比对，再读一次滚动条比例：纯文本/表格这种周期性内容光靠图像会有歧义
        var dFrac = 0.0
        var fracNow = 0.0
        if let frac = ScrollSession.scrollFraction(at: anchorPoint) {
            if let pf = prevFraction { dFrac = frac - pf }
            prevFraction = frac
            fracNow = frac
        }
        let dImage = shift(prev: prevGray, cur: f.gray)
        let conf = dImage.map { ScrollSession.shiftConfidence(prev: prevGray, cur: f.gray,
                                                              width: width, height: height, d: $0) } ?? -1

        let limit = Int(Double(height) * 0.92)
        // 这一轮理论上应该滚了多少像素（滚轮是 pixel 单位，图像是 Retina 像素，要乘 scale）
        let expected = Double(scrollAmount) * Double(scale)
        // 图像法在等距文本上会稳定地“锁定成一行高”（比如 32），这种值必须否掉，
        // 判断标准就是它跟这一轮实际发出去的滚轮量对不上
        var imageTrusted = (dImage ?? 0) > 2 && conf > 0.55
        // 只有在“还有滚动条比例这条后路”时才否掉图像结果，否则宁可留着图像信号
        if imageTrusted, dFrac > 1e-6, expected > 80, let di = dImage,
           abs(Double(di) - expected) > expected * 0.4 {
            imageTrusted = false
        }
        // 纯文本这类图像永远认不出来的内容，标定一次都不可能发生：
        // 用“这一轮我发了多少滚轮 + 滚动条走了多少比例”直接反推每 1.0 比例对应多少像素。
        // 只在文档没滚到底（<0.85）时做，避免到最后一段被夹住算出离谱的常数。
        if !imageTrusted, pixelsPerFraction <= 0, dFrac > 1e-4, fracNow < 0.85, scrollAmount > 0 {
            let per = Double(scrollAmount) * Double(scale) / dFrac
            if per > 500, per < 400_000 {
                pixelsPerFraction = per
                fractionCalibrations = 1
            }
        }
        var d = 0
        if imageTrusted, let di = dImage {
            d = di
            if dFrac > 1e-5 {
                let per = Double(di) / dFrac
                if pixelsPerFraction > 0, abs(per - pixelsPerFraction) / pixelsPerFraction < 0.12 {
                    fractionCalibrations += 1
                } else {
                    fractionCalibrations = 1
                }
                pixelsPerFraction = per
            }
        } else if dFrac > 1e-6, pixelsPerFraction > 0 {
            // 图像认不出来（纯文本这种内容重复的）时，用"滚动条走了多少"折算像素。
            // 标定还没稳的时候，要求它和"这轮发出去的滚轮量"对得上，避免读到别的滚动条
            let cand = Int((dFrac * pixelsPerFraction).rounded())
            let plausible = fractionCalibrations >= 2
                || (expected > 0 && abs(Double(cand) - expected) <= expected * 0.25)
            if cand > 2, cand <= limit, plausible {
                d = cand
                if fractionCalibrations < 2 { fractionCalibrations += 1 }
            }
        }

        if ProcessInfo.processInfo.environment["SNIPSPOT_TRACE"] != nil {
            let line = "tick dImg=\(String(describing: dImage)) conf=\(String(format: "%.2f", conf)) dFrac=\(String(format: "%.6f", dFrac)) pxPerFrac=\(Int(pixelsPerFraction)) d=\(d) rows=\(rowsAdded) amt=\(scrollAmount)\n"
            if let h2 = FileHandle(forWritingAtPath: "/tmp/scrolltrace.log") {
                h2.seekToEndOfFile(); h2.write(line.data(using: .utf8)!); h2.closeFile()
            } else { try? line.write(toFile: "/tmp/scrolltrace.log", atomically: true, encoding: .utf8) }
        }

        guard d > 2, d <= limit else {
            emptyTicks += 1
            // 滚太快匹配不上时退一半滚轮量再试
            if autoScroll, emptyTicks == 2 { scrollAmount = max(60, scrollAmount / 2) }
            // 自动模式：连续 4 轮（约 2.4s）没动就当作到底；手动模式宽限到 10 轮（约 4s）
            if emptyTicks >= (autoScroll ? 4 : 10) { finish() }
            return
        }
        emptyTicks = 0
        if autoScroll {
            // 让每轮大概滚掉半屏多一点：太少会慢，太多会拼不上
            let target = Int(Double(height) * 0.45)
            let cap = Int32(Double(height) * 0.55 / Double(scale))
            if d < target * 7 / 10 {
                scrollAmount = min(cap, scrollAmount * 3 / 2 + 20)
            } else if d > target * 13 / 10 {
                scrollAmount = max(60, scrollAmount * 2 / 3)
            }
        }
        let totalRows = composite.count / (width * 4)
        if totalRows + d > maxRows { finish(); return }
        let start = (height - d) * width * 4
        composite.append(contentsOf: f.rgba[start...])
        rowsAdded += d
        fractionAtLastAppend = prevFraction
    }

    /// 收尾：最后一段经常因为动画没停稳少拼几行，这里按滚动条比例把尾巴补齐
    private func appendTailIfNeeded() {
        guard pixelsPerFraction > 0, let last = fractionAtLastAppend,
              let frac = ScrollSession.scrollFraction(at: anchorPoint) else { return }
        let delta = frac - last
        guard delta > 1e-6 else { return }
        var d = Int((delta * pixelsPerFraction).rounded())
        d = min(max(d, 3), height)
        guard let f = grab(), f.w == width, f.h == height else { return }
        let totalRows = composite.count / (width * 4)
        guard totalRows + d <= maxRows else { return }
        let start = (height - d) * width * 4
        composite.append(contentsOf: f.rgba[start...])
        rowsAdded += d
        fractionAtLastAppend = frac
    }

    func finish() {
        guard !stopped else { return }
        stopped = true
        timer?.invalidate(); timer = nil
        hud?.close(); hud = nil
        appendTailIfNeeded()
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
    static func estimateShift(prev: [UInt8], cur: [UInt8], width w: Int, height h: Int,
                              hint: Int? = nil) -> Int? {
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
        // 内容高度重复（表格、等距文本行）时，d、d+行高、d+2×行高… 都能对得很齐。
        // 以前这里直接判“没动”，结果对纯文本几乎必定在第一轮之后停掉。
        // 现在改成：挑一个"像真的"的解——优先贴近上一轮的位移，没有参照就取最小的那个。
        // 内容周期重复（纯文本每行一样高、表格）时，d、d+行高… 都能对得很齐，
        // 单靠图像无法判断到底滚了几行：这里交还 nil，让调用方用滚动条比例去定夺。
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