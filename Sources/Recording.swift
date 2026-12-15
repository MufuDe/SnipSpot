import AppKit
import ScreenCaptureKit
import AVFoundation

/// 屏幕录制：区域 / 整屏，写 MP4，暂停后时间轴不留空洞。
final class RecordingSession: NSObject, SCStreamOutput, SCStreamDelegate {

    static var current: RecordingSession?

    enum State { case idle, recording, paused }

    private(set) var state: State = .idle
    private let screen: NSScreen
    private let rect: NSRect                  // 全局屏幕坐标（左下原点）
    private let scale: CGFloat                // 像素 / point
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "snipspot.record.io")
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var outputURL: URL?
    private var started = false
    private var frames = 0
    private var lastOffset: TimeInterval = 0
    private var firstPTS: CMTime?
    private var sessionStart: CFTimeInterval?
    private var pausedTotal: CMTime = .zero
    private var pauseStarted: CMTime?
    private var elapsed: TimeInterval = 0
    private var tickTimer: Timer?
    private var secondsBase: TimeInterval = 0
    var onFinish: ((URL) -> Void)?
    var onError: ((String) -> Void)?
    var onTick: ((TimeInterval, State) -> Void)?

    init(screen: NSScreen, rect: NSRect) {
        self.screen = screen
        self.rect = rect
        self.scale = screen.backingScaleFactor
    }

    // MARK: - 开始

    func start() {
        state = .recording
        // 选区对齐到像素网格：宽高都取偶数像素，sourceRect 与输出尺寸严格同比例
        let pxW0 = max(2, Int((rect.width * scale).rounded()) & ~1)
        let pxH0 = max(2, Int((rect.height * scale).rounded()) & ~1)
        var cfgRect = rect
        cfgRect.size.width = CGFloat(pxW0) / scale
        cfgRect.size.height = CGFloat(pxH0) / scale

        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            guard let content else {
                DispatchQueue.main.async {
                    self.state = .idle
                    self.onError?("拿不到屏幕内容：\(error?.localizedDescription ?? "未知错误")。请到「系统设置 → 隐私与安全性 → 屏幕录制」里给 SnipSpot 打勾后重开。")
                }
                return
            }
            let did = (self.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            guard let display = content.displays.first(where: { $0.displayID == did }) else {
                DispatchQueue.main.async {
                    self.state = .idle
                    self.onError?("没找到这块屏幕，换个屏幕再试。")
                }
                return
            }
            // 把我们自己的框/控制条排除掉，录像里就不会出现这些紫线和计时器
            let numbers = Set(RecordingOverlay.ownWindowNumbers())
            let exclude = content.windows.filter { numbers.contains($0.windowID) }

            let filter = SCContentFilter(display: display, excludingWindows: exclude)
            let cfg = SCStreamConfiguration()
            cfg.width = pxW0
            cfg.height = pxH0
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            cfg.queueDepth = 6
            cfg.showsCursor = true
            cfg.capturesAudio = false
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.scalesToFit = false
            // sourceRect 用点、左上原点；起始点也吸到像素网格，避免半像素导致的模糊/偏移
            let originXpt = ((cfgRect.minX - self.screen.frame.minX) * self.scale).rounded() / self.scale
            let originYpt = ((self.screen.frame.maxY - cfgRect.maxY) * self.scale).rounded() / self.scale
            cfg.sourceRect = CGRect(x: originXpt, y: originYpt,
                                    width: cfgRect.width, height: cfgRect.height)

            let stream = SCStream(filter: filter, configuration: cfg, delegate: self)
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
            } catch {
                DispatchQueue.main.async {
                    self.state = .idle
                    self.onError?("启动录制失败：\(error.localizedDescription)")
                }
                return
            }
            self.stream = stream
            stream.startCapture { err in
                if let err {
                    DispatchQueue.main.async {
                        self.state = .idle
                        self.onError?("录制没起来：\(err.localizedDescription)")
                    }
                }
            }
            DispatchQueue.main.async { self.startTimer() }
        }
    }

    private func startTimer() {
        secondsBase = 0
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self, self.state != .idle else { return }
            if self.state == .recording { self.secondsBase += 0.2 }
            self.onTick?(self.secondsBase, self.state)
        }
        RunLoop.main.add(t, forMode: .common)
        tickTimer = t
    }

    // MARK: - 暂停 / 停止

    func pause() {
        guard state == .recording else { return }
        state = .paused
        pauseStarted = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
        onTick?(secondsBase, state)
    }

    func resume() {
        guard state == .paused else { return }
        if let ps = pauseStarted {
            let now = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
            pausedTotal = CMTimeAdd(pausedTotal, CMTimeSubtract(now, ps))
        }
        pauseStarted = nil
        state = .recording
        onTick?(secondsBase, state)
    }

    func stop() {
        guard state != .idle else { return }
        if let ps = pauseStarted {
            let now = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
            pausedTotal = CMTimeAdd(pausedTotal, CMTimeSubtract(now, ps))
            pauseStarted = nil
        }
        state = .idle
        tickTimer?.invalidate()
        tickTimer = nil
        if ProcessInfo.processInfo.environment["SNIPSPOT_RECLOG"] != nil {
            Log.write("rec 停止：共 \(frames) 帧，最后一帧 offset=\(String(format: "%.2f", lastOffset))s，计时 \(String(format: "%.2f", secondsBase))s")
        }
        stream?.stopCapture { _ in
            // 收尾必须和收帧在同一个串行队列上，AVAssetWriter 不是线程安全的
            self.queue.async { self.finishSession() }
        }
        stream = nil
    }

    private func finishSession() {
        // 内容静止时系统不送新帧，收尾要把时长补到"实际录了多久"，
        // 否则成片只有零点几秒，播放器一打开就结束。
        var endSeconds = lastOffset + 0.05
        if let st = sessionStart {
            var dt = CACurrentMediaTime() - st
            dt -= pausedTotal.seconds
            endSeconds = max(endSeconds, dt)
        }
        guard frames > 0, let writer, writer.status == .writing else {
            let err = (writer?.error as NSError?)?.description ?? "没有录到任何画面"
            DispatchQueue.main.async {
                RecordingSession.current = nil
                self.onError?("这段没成功：\(err)")
            }
            return
        }
        writer.endSession(atSourceTime: CMTime(seconds: endSeconds, preferredTimescale: 600))
        input?.markAsFinished()
        let url = outputURL
        writer.finishWriting {
            DispatchQueue.main.async {
                RecordingSession.current = nil
                if let url, FileManager.default.fileExists(atPath: url.path),
                   writer.status == .completed {
                    self.onFinish?(url)
                } else {
                    self.onError?("这段保存失败：\(writer.error?.localizedDescription ?? "未知原因")")
                }
            }
        }
    }

    // MARK: - 收帧

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // 暂停期间完全不写帧，恢复后时间戳接着走（中间那段靠 pausedTotal 扣掉）
        guard type == .screen, state == .recording else { return }
        guard CMSampleBufferIsValid(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              statusRaw == SCFrameStatus.complete.rawValue else { return }

        if writer == nil { setupWriter() }
        guard let writer, let input, writer.status == .writing else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if firstPTS == nil { firstPTS = pts; sessionStart = CACurrentMediaTime() }
        guard let first = firstPTS else { return }

        // 暂停期间不写帧，时间戳减掉暂停时长，成片里不会出现一段定格
        let offset = CMTimeSubtract(CMTimeSubtract(pts, first), pausedTotal)
        guard offset.seconds >= 0 else { return }

        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sampleBuffer),
                                        presentationTimeStamp: offset,
                                        decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        let ok = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                       sampleBuffer: sampleBuffer,
                                                       sampleTimingEntryCount: 1,
                                                       sampleTimingArray: &timing,
                                                       sampleBufferOut: &retimed)
        guard ok == noErr, let out = retimed else { return }
        frames += 1
        lastOffset = offset.seconds
        if ProcessInfo.processInfo.environment["SNIPSPOT_RECLOG"] != nil, frames % 15 == 0 {
            Log.write("rec: 第 \(frames) 帧 offset=\(String(format: "%.2f", offset.seconds))s")
        }
        if input.isReadyForMoreMediaData {
            if !input.append(out) {
                if ProcessInfo.processInfo.environment["SNIPSPOT_RECLOG"] != nil {
                    Log.write("rec append 失败：\(String(describing: writer.error))")
                }
            }
        }
    }

    private func setupWriter() {
        let dir = RecordingSession.saveDirectory()
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = dir.appendingPathComponent("录制 \(f.string(from: Date())).mp4")
        outputURL = url
        try? FileManager.default.removeItem(at: url)

        let pxW = max(2, Int((rect.width * scale).rounded()) & ~1)
        let pxH = max(2, Int((rect.height * scale).rounded()) & ~1)
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mp4) else {
            DispatchQueue.main.async { self.onError?("建不了视频文件：\(dir.path)") }
            return
        }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: pxW,
            AVVideoHeightKey: pxH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(2_000_000, pxW * pxH * 5),
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let inp = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        inp.expectsMediaDataInRealTime = true
        if w.canAdd(inp) { w.add(inp) }
        w.startWriting()
        w.startSession(atSourceTime: .zero)
        writer = w
        input = inp
        started = true
    }

    static func saveDirectory() -> URL {
        let base = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let dir = base.appendingPathComponent("SnipSpot", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            if self.state != .idle {
                self.state = .idle
                self.tickTimer?.invalidate()
                self.onError?("录制被系统中断：\(error.localizedDescription)")
            }
        }
    }
}

// MARK: - 选框 / 边框（投影用同一个窗口）

/// 全屏选框：先拉一块区域，松手后下面浮出「开始 / 取消」；录制中只留一圈紫线。
final class RecordingOverlay: NSWindow {

    private static var current: RecordingOverlay?
    private static var bar: RecordingBar?
    private static var frameWindow: RecordingFrameWindow?

    private let host: NSScreen
    private let view: RecordingOverlayView

    static func ownWindowNumbers() -> [CGWindowID] {
        var nums: [CGWindowID] = []
        if let w = current, w.isVisible { nums.append(CGWindowID(w.windowNumber)) }
        if let w = bar, w.isVisible { nums.append(CGWindowID(w.windowNumber)) }
        if let w = frameWindow, w.isVisible { nums.append(CGWindowID(w.windowNumber)) }
        return nums
    }

    /// 框选区域后开始录
    static func beginRegion() {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main else { return }
        let win = RecordingOverlay(screen: screen)
        current = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        win.makeFirstResponder(win.contentView)
    }

    /// 整屏直接录（鼠标所在那块屏）
    static func beginScreen() {
        guard RecordingSession.current == nil else {
            Toast.show("已经在录了，先停止当前这段")
            return
        }
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main else { return }
        let rect = NSRect(x: screen.frame.minX, y: screen.frame.minY,
                          width: screen.frame.width, height: screen.frame.height)
        startRecording(screen: screen, rect: rect)
    }

    static func startRecording(screen: NSScreen, rect: NSRect, countdown: Int = 3) {
        guard RecordingSession.current == nil else { return }
        current?.orderOut(nil)
        current = nil

        let fw = RecordingFrameWindow(rect: rect)
        frameWindow = fw
        fw.orderFrontRegardless()

        // 倒计时放在区域内正中间，让用户有时间把要录的东西摆好
        if ProcessInfo.processInfo.environment["SNIPSPOT_NOCOUNTDOWN"] == nil, countdown > 0 {
            RecordCountdown.show(rect: rect, seconds: countdown) {
                begin(screen: screen, rect: rect)
            }
            return
        }
        begin(screen: screen, rect: rect)
    }

    private static func begin(screen: NSScreen, rect: NSRect) {
        let session = RecordingSession(screen: screen, rect: rect)
        RecordingSession.current = session
        let control = RecordingBar(session: session)
        bar = control
        control.show(near: rect, on: screen)

        session.onTick = { secs, state in
            control.update(seconds: secs, state: state)
        }
        session.onFinish = { url in
            cleanup()
            // 录完直接进编辑器：能先看一遍、掐头去尾，再决定导出
            VideoEditor.open(url)
        }
        session.onError = { msg in
            cleanup()
            let a = NSAlert()
            a.messageText = "录制中断"
            a.informativeText = msg
            a.addButton(withTitle: "好")
            a.runModal()
        }
        session.start()
    }

    static func cleanup() {
        RecordingSession.current = nil
        bar?.close()
        bar = nil
        frameWindow?.close()
        frameWindow = nil
        current?.orderOut(nil)
        current = nil
    }

    init(screen: NSScreen) {
        host = screen
        view = RecordingOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        ignoresMouseEvents = false
        contentView = view
        view.onStart = { [weak self] rect in
            guard let self else { return }
            // 覆盖层视图是 flipped（左上原点），这里要换成全屏的左下原点坐标
            let global = NSRect(x: self.host.frame.minX + rect.minX,
                                y: self.host.frame.maxY - rect.maxY,
                                width: rect.width, height: rect.height)
            RecordingOverlay.startRecording(screen: self.host, rect: global)
        }
        view.onCancel = {
            RecordingOverlay.cleanup()
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { RecordingOverlay.cleanup(); return }
        if event.keyCode == 36 || event.keyCode == 49 { view.confirmNow(); return }
        super.keyDown(with: event)
    }
}

final class RecordingOverlayView: NSView {
    var onStart: ((NSRect) -> Void)?
    var onCancel: (() -> Void)?

    private var start: NSPoint?
    private var sel: NSRect = .zero
    private var dragging = false
    private var locked = false
    private var startRect: NSRect = .zero
    private var cancelRect: NSRect = .zero

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    private func point(_ e: NSEvent) -> NSPoint { convert(e.locationInWindow, from: nil) }

    override func mouseDown(with event: NSEvent) {
        if locked {
            if startRect.contains(point(event)) { confirmNow(); return }
            if cancelRect.contains(point(event)) { onCancel?(); return }
            // 点别处：重新框
            locked = false
            sel = .zero
            needsDisplay = true
            return
        }
        start = point(event)
        sel = NSRect(origin: start!, size: .zero)
        dragging = true
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let s = start else { return }
        let p = point(event)
        sel = NSRect(x: min(s.x, p.x), y: min(s.y, p.y),
                     width: abs(p.x - s.x), height: abs(p.y - s.y)).integral
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragging = false
        if sel.width > 8, sel.height > 8 {
            locked = true
        } else {
            sel = .zero
            locked = false
        }
        needsDisplay = true
    }

    func confirmNow() {
        guard locked, sel.width > 8, sel.height > 8 else { return }
        onStart?(sel)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.42).setFill()
        bounds.fill()
        if !sel.isEmpty {
            // 选区内不发黑
            NSGraphicsContext.saveGraphicsState()
            NSColor.clear.setFill()
            sel.fill(using: .copy)
            NSGraphicsContext.restoreGraphicsState()

            NSColor(srgbRed: 0.64, green: 0.45, blue: 0.98, alpha: 1).setStroke()
            let border = NSBezierPath(rect: sel.insetBy(dx: -0.75, dy: -0.75))
            border.lineWidth = 1.5
            border.stroke()

            // 尺寸角标
            let w = Int(sel.width * (window?.backingScaleFactor ?? 2))
            let h = Int(sel.height * (window?.backingScaleFactor ?? 2))
            let text = "\(w) × \(h)"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white
            ]
            let ts = (text as NSString).size(withAttributes: attrs)
            let chip = NSRect(x: sel.minX, y: max(4, sel.minY - 26),
                              width: ts.width + 16, height: 22)
            NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.92).setFill()
            NSBezierPath(roundedRect: chip, xRadius: 6, yRadius: 6).fill()
            (text as NSString).draw(at: NSPoint(x: chip.minX + 8,
                                                y: chip.midY - ts.height / 2),
                                    withAttributes: attrs)

            if locked { drawActionBar() }
        } else if !locked {
            drawHint()
        }
    }

    private func drawHint() {
        let text = "拖一块区域开始录制 · Esc 取消"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let ts = (text as NSString).size(withAttributes: attrs)
        let chip = NSRect(x: bounds.midX - ts.width / 2 - 14,
                          y: bounds.midY - 60,
                          width: ts.width + 28, height: 30)
        NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: chip, xRadius: 8, yRadius: 8).fill()
        (text as NSString).draw(at: NSPoint(x: chip.minX + 14, y: chip.midY - ts.height / 2),
                                withAttributes: attrs)
    }

    private func drawActionBar() {
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let w0 = ("开始录制" as NSString).size(withAttributes: attrs).width + 52
        let w1 = ("取消" as NSString).size(withAttributes: attrs).width + 30
        let total = w0 + w1 + 10
        var x = sel.midX - total / 2
        var y = sel.maxY + 10
        if y + 34 > bounds.height - 8 { y = max(8, sel.minY - 44) }
        x = max(8, min(x, bounds.width - total - 8))
        let panel = NSRect(x: x, y: y, width: total, height: 34)
        NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: panel, xRadius: 9, yRadius: 9).fill()

        startRect = NSRect(x: panel.minX + 4, y: panel.minY + 4, width: w0, height: 26)
        cancelRect = NSRect(x: startRect.maxX + 2, y: panel.minY + 4, width: w1, height: 26)

        // 红色圆点
        NSColor(srgbRed: 0.95, green: 0.27, blue: 0.25, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: startRect.minX + 12, y: startRect.midY - 5,
                                    width: 10, height: 10)).fill()
        ("开始录制" as NSString).draw(at: NSPoint(x: startRect.minX + 28,
                                                 y: startRect.midY - 8),
                                      withAttributes: attrs)

        NSColor.white.withAlphaComponent(0.10).setFill()
        NSRect(x: cancelRect.minX - 4, y: panel.minY + 8, width: 1, height: 18).fill()
        ("取消" as NSString).draw(at: NSPoint(x: cancelRect.minX + 10, y: cancelRect.midY - 8),
                                  withAttributes: attrs)
    }
}

/// 录制中只是框一圈紫线，不挡鼠标
final class RecordingFrameWindow: NSWindow {
    private let rectInScreen: NSRect

    init(rect: NSRect) {
        rectInScreen = rect
        super.init(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = RecordingFrameView(frame: NSRect(origin: .zero, size: rect.size))
    }

    override var canBecomeKey: Bool { false }
}

final class RecordingFrameView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.64, green: 0.45, blue: 0.98, alpha: 0.95).setStroke()
        let p = NSBezierPath(rect: bounds.insetBy(dx: 0.75, dy: 0.75))
        p.lineWidth = 1.5
        p.stroke()
    }
}

/// 录制中的控制条：■ 停止、⏸ 暂停、红点、计时
final class RecordingBar: NSWindow {

    private let view: RecordingBarView
    private weak var session: RecordingSession?

    init(session: RecordingSession) {
        self.session = session
        view = RecordingBarView(frame: NSRect(x: 0, y: 0, width: 172, height: 40))
        super.init(contentRect: NSRect(x: 0, y: 0, width: 172, height: 40),
                   styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = view
        view.onStop = { session.stop() }
        view.onPause = { [weak session] in
            guard let session else { return }
            if session.state == .paused { session.resume() } else { session.pause() }
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func update(seconds: TimeInterval, state: RecordingSession.State) {
        view.seconds = seconds
        view.paused = state == .paused
        view.needsDisplay = true
    }

    /// 贴在选区下方；下面是屏幕底边就放到选区上方
    func show(near rect: NSRect, on screen: NSScreen) {
        let f = screen.frame
        var y = rect.minY - frame.height - 10
        if y < f.minY + 8 { y = rect.maxY + 10 }
        if y + frame.height > f.maxY - 8 { y = rect.maxY - frame.height - 10 }
        var x = rect.midX - frame.width / 2
        x = max(f.minX + 8, min(x, f.maxX - frame.width - 8))
        setFrameOrigin(NSPoint(x: x, y: y))
        makeKeyAndOrderFront(nil)
        makeFirstResponder(contentView)
    }
}

final class RecordingBarView: NSView {
    var onStop: (() -> Void)?
    var onPause: (() -> Void)?
    var seconds: TimeInterval = 0
    var paused = false

    private var stopRect: NSRect = .zero
    private var pauseRect: NSRect = .zero

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.94).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.10).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        stopRect = NSRect(x: 8, y: 8, width: 24, height: 24)
        pauseRect = NSRect(x: 36, y: 8, width: 24, height: 24)

        NSColor.white.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: NSRect(x: 15, y: 15, width: 10, height: 10),
                     xRadius: 2, yRadius: 2).fill()

        NSColor.white.withAlphaComponent(0.85).setStroke()
        if paused {
            let tri = NSBezierPath()
            tri.move(to: NSPoint(x: 43, y: 14))
            tri.line(to: NSPoint(x: 43, y: 26))
            tri.line(to: NSPoint(x: 53, y: 20))
            tri.close()
            tri.fill()
        } else {
            NSRect(x: 43, y: 14, width: 3.5, height: 12).fill()
            NSRect(x: 49, y: 14, width: 3.5, height: 12).fill()
        }

        // 红点
        NSColor(srgbRed: 0.95, green: 0.27, blue: 0.25, alpha: paused ? 0.5 : 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 70, y: 15, width: 10, height: 10)).fill()

        let total = Int(seconds.rounded())
        let text = String(format: "%02d:%02d", total / 60, total % 60)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        (text as NSString).draw(at: NSPoint(x: 86, y: 12), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if stopRect.contains(p) { onStop?() }
        else if pauseRect.contains(p) { onPause?() }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || event.keyCode == 36 { onStop?(); return }
        if event.keyCode == 49 { onPause?(); return }
        super.keyDown(with: event)
    }
}
/// 开始录制前的倒计时：压在选区正中，3 → 2 → 1，Esc 可以取消
enum RecordCountdown {
    private static var win: CountdownWindow?

    static func show(rect: NSRect, seconds: Int, completion: @escaping () -> Void) {
        let w = CountdownWindow(rect: rect)
        win = w
        var left = seconds
        w.onCancel = {
            CountdownTimer.shared.cancel()
            w.close()
            win = nil
            RecordingOverlay.cleanup()
        }
        w.orderFrontRegardless()
        CountdownTimer.shared.start(seconds: seconds) { n in
            left = n
            w.update(left)
        } done: {
            w.close()
            win = nil
            completion()
        }
    }
}

final class CountdownTimer {
    static let shared = CountdownTimer()
    private var timer: Timer?

    func start(seconds: Int, tick: @escaping (Int) -> Void, done: @escaping () -> Void) {
        cancel()
        var left = seconds
        tick(left)
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] timer in
            left -= 1
            if left <= 0 {
                timer.invalidate()
                self?.timer = nil
                done()
            } else {
                tick(left)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }
}

final class CountdownWindow: NSWindow {
    private let view2: CountdownView
    var onCancel: (() -> Void)?

    init(rect: NSRect) {
        view2 = CountdownView(frame: NSRect(origin: .zero, size: rect.size))
        super.init(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = view2
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func update(_ n: Int) { view2.number = n; view2.needsDisplay = true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?(); return }
        super.keyDown(with: event)
    }
}

final class CountdownView: NSView {
    var number = 3
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.25).setFill()
        bounds.fill()

        let circle = NSRect(x: bounds.midX - 52, y: bounds.midY - 62, width: 104, height: 104)
        NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.82).setFill()
        NSBezierPath(ovalIn: circle).fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        let ring = NSBezierPath(ovalIn: circle.insetBy(dx: 0.5, dy: 0.5))
        ring.lineWidth = 1
        ring.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 54, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let text = "\(number)"
        let ts = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: circle.midX - ts.width / 2,
                                            y: circle.midY - ts.height / 2),
                                withAttributes: attrs)

        let tip = "开始录制倒计时 · Esc 取消"
        let tattrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92)
        ]
        let tsize = (tip as NSString).size(withAttributes: tattrs)
        let chip = NSRect(x: bounds.midX - tsize.width / 2 - 10,
                          y: circle.maxY + 10,
                          width: tsize.width + 20, height: 24)
        NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.72).setFill()
        NSBezierPath(roundedRect: chip, xRadius: 7, yRadius: 7).fill()
        (tip as NSString).draw(at: NSPoint(x: chip.minX + 10, y: chip.midY - tsize.height / 2),
                               withAttributes: tattrs)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { (window as? CountdownWindow)?.onCancel?() }
    }
}
