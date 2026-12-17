import AppKit

enum CaptureMode {
    case normal      // 框选 + 工具栏（F1）
    case autoCopy    // 松开鼠标直接复制（⌘F1）
    case scroll      // 框选后直接开始滚动捕获
    case ocr         // 框选后识别文字 / 二维码
    case perspective // 四点透视校正
}

@MainActor
final class CaptureController {
    static let shared = CaptureController()

    private var windows: [OverlayWindow] = []
    /// 调试用：当前覆盖层
    var overlayView: OverlayView? { windows.first?.contentView as? OverlayView }
    private var active = false
    private var cursorPushed = false
    private var mode: CaptureMode = .normal

    func start(mode: CaptureMode = .normal, preset: NSRect? = nil, ignoringDelay: Bool = false) {
        if !ignoringDelay, Settings.captureDelay > 0 {
            let secs = Settings.captureDelay
            Toast.show("\(secs) 秒后截屏…")
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(secs)) {
                self.start(mode: mode, preset: preset, ignoringDelay: true)
            }
            return
        }
        self.mode = mode
        // 上一次截图被系统弹窗等打断时，把残留状态清掉，避免之后热键失灵
        if active {
            if windows.contains(where: { $0.isVisible }) { return }
            windows.removeAll()
            popCursor()
            active = false
        }
        guard ScreenCapturer.hasPermission() else {
            // 交给系统弹窗处理，不额外叠一个自己的对话框
            ScreenCapturer.requestPermission()
            active = false
            return
        }
        active = true
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()
        cursorPushed = true
        Task {
            do {
                var shots = (try? await ScreenCapturer.captureAll()) ?? []
                if shots.isEmpty { shots = ScreenCapturer.captureFallback() }
                if shots.isEmpty {
                    self.fail("屏幕捕获失败：请确认“系统设置 → 隐私与安全性 → 屏幕录制”里已勾选本程序，然后重启程序。")
                    return
                }
                self.present(shots)
                if let preset { self.applyPreset(preset) }
            } catch {
                self.fail("屏幕捕获失败：\(error.localizedDescription)")
            }
        }
    }

    private func present(_ shots: [ScreenShot], configure: ((OverlayView) -> Void)? = nil) {
        guard active else { return }
        for shot in shots {
            let w = OverlayWindow(contentRect: shot.screen.frame,
                                  styleMask: .borderless,
                                  backing: .buffered,
                                  defer: false)
            w.isReleasedWhenClosed = false
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            w.acceptsMouseMovedEvents = true
            w.owner = self
            let view = OverlayView(shot: shot, controller: self)
            view.autoCopyOnRelease = (mode == .autoCopy)
            view.scrollOnRelease = (mode == .scroll)
            view.ocrOnRelease = (mode == .ocr)
            view.quadRequested = (mode == .perspective)
            view.frame = NSRect(origin: .zero, size: shot.screen.frame.size)
            w.contentView = view
            w.setFrame(shot.screen.frame, display: true)
            configure?(view)
            w.makeKeyAndOrderFront(nil)
            w.makeFirstResponder(view)
            windows.append(w)
        }
    }

    /// 用上一次的选区直接再截一次
    func captureLastRegion() {
        guard let r = Settings.lastRegionRect else {
            Toast.show("还没有上一次的截图区域，先框选一次")
            return
        }
        start(mode: .normal, preset: r)
    }

    /// 滚动捕获：自动滚屏抓帧，拼完把长图交给编辑器
    func startScroll(viewRect: NSRect, screen: NSScreen) {
        for w in windows where w.isVisible {
            (w.contentView as? OverlayView)?.enterScrollRunning()
            w.ignoresMouseEvents = true
        }
        let session = ScrollSession(screen: screen, rect: viewRect)
        session.onImage = { [weak self] img, scr in
            guard let self else { return }
            // 先把遮罩层收掉，再拿长图开编辑器
            let list = self.windows
            self.windows.removeAll()
            list.forEach { $0.orderOut(nil); $0.close() }
            self.popCursor()
            self.active = false
            self.editImage(img, on: scr)
        }
        session.start()
    }

    /// 框选完直接识别文字 / 二维码
    func finishOCR(from view: OverlayView, rect: NSRect) {
        guard let cg = view.cropCleanCG(rect) else {
            teardown()
            Toast.show("这块没裁到内容，再试一次")
            return
        }
        teardown()
        Toast.show("正在识别文字 / 二维码…")
        DispatchQueue.global(qos: .userInitiated).async {
            let r = OCRService.recognize(cg)
            DispatchQueue.main.async {
                guard !r.isEmpty else {
                    Toast.show("这块里没识别到文字或二维码")
                    return
                }
                let pb = NSPasteboard.general
                pb.clearContents()
                let auto = r.text.isEmpty ? (r.codes.first ?? "") : r.textWithPreferredBreaks
                pb.setString(auto, forType: .string)
                OCRResultPanel.show(r)
            }
        }
    }

    /// 打开一张现成的图编辑（滚动捕获结果）
    func editImage(_ img: NSImage, on screen: NSScreen) {
        guard !active else { return }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let cg = ctx.makeImage() else { return }
        let placeholder = NSImage(cgImage: cg, size: screen.frame.size)
        let shot = ScreenShot(screen: screen, cg: cg, image: placeholder,
                              pixelated: placeholder, sampler: nil, scale: 1)
        active = true
        NSApp.activate(ignoringOtherApps: true)
        present([shot]) { view in
            view.quadRequested = false   // 打开图片编辑时别再进四点模式
            view.configureForImage(img)
        }
    }

    private func applyPreset(_ r: NSRect) {
        for w in windows {
            guard let v = w.contentView as? OverlayView, let s = w.screen else { continue }
            guard s.frame.intersects(r) else { continue }
            let f = s.frame
            let rect = NSRect(x: r.minX - f.minX, y: f.maxY - r.maxY,
                              width: r.width, height: r.height)
            v.applyPreset(rect)
            return
        }
    }

    /// 按空格重新编辑一张贴图：抓一张当前屏幕做背景，把贴图原位还原成可编辑状态
    func editPin(_ pin: PinWindow) {
        guard !active else { return }
        guard ScreenCapturer.hasPermission() else {
            ScreenCapturer.requestPermission()
            return
        }
        let target = pin.screen ?? NSScreen.main
        active = true
        NSApp.activate(ignoringOtherApps: true)
        Task {
            var shots = (try? await ScreenCapturer.captureAll()) ?? []
            if shots.isEmpty { shots = ScreenCapturer.captureFallback() }
            guard let shot = shots.first(where: { $0.screen === target }) ?? shots.first else {
                self.fail("屏幕捕获失败：请检查“屏幕录制”权限。")
                return
            }
            self.present([shot]) { view in
                view.quadRequested = false   // 贴图编辑不要套四点模式
                let sf = shot.screen.frame
                let pf = pin.frame
                let rect = NSRect(x: pf.minX - sf.minX,
                                  y: sf.maxY - pf.maxY,
                                  width: pf.width,
                                  height: pf.height)
                view.configureForPin(pin, rect: rect)
            }
        }
    }

    // MARK: - 演示模式（无需屏幕录制权限，纯粹用来检查界面布局）

    func startDemo(editMode: Bool) {
        guard !active else { return }
        active = true
        guard let screen = NSScreen.main else { return }
        let size = screen.frame.size
        let scale = screen.backingScaleFactor
        let img = demoImage(size: size, scale: scale)
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let shot = ScreenShot(screen: screen, cg: cg, image: img, pixelated: img,
                              sampler: PixelSampler(cg: cg), scale: scale)
        present([shot])
        guard let view = windows.first?.contentView as? OverlayView else { return }
        if CommandLine.arguments.contains("--demo-hover") {
            view.demoHover(at: NSPoint(x: size.width * 0.45, y: size.height * 0.5))
            return
        }
        guard editMode else { return }
        let r = NSRect(x: size.width * 0.2, y: size.height * 0.25,
                       width: size.width * 0.42, height: size.height * 0.4)
        view.startDemo(rect: r)
    }

    private func demoImage(size: NSSize, scale: CGFloat) -> NSImage {
        let img = NSImage(size: size)
        img.lockFocus()
        let gradient = NSGradient(colors: [NSColor(srgbRed: 0.98, green: 0.97, blue: 0.94, alpha: 1),
                                           NSColor(srgbRed: 0.92, green: 0.94, blue: 0.98, alpha: 1)])!
        gradient.draw(in: NSRect(origin: .zero, size: size), angle: -60)
        let blocks: [NSColor] = [.systemRed, .systemOrange, .systemGreen, .systemTeal, .systemBlue, .systemPurple]
        for (i, c) in blocks.enumerated() {
            c.setFill()
            NSRect(x: size.width * 0.1 + CGFloat(i) * 90,
                   y: size.height * 0.55 + CGFloat(i % 3) * 24,
                   width: 76, height: 60).fill()
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 42, weight: .bold),
            .foregroundColor: NSColor.black.withAlphaComponent(0.75)
        ]
        ("SnipSpot 演示画面" as NSString).draw(at: NSPoint(x: size.width * 0.1, y: size.height * 0.3),
                                          withAttributes: attrs)
        let small: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .regular),
            .foregroundColor: NSColor.black.withAlphaComponent(0.55)
        ]
        ("ABCDEFGHIJKLMNOPQRSTUVWXYZ  0123456789  []{}()<>" as NSString)
            .draw(at: NSPoint(x: size.width * 0.1, y: size.height * 0.2), withAttributes: small)
        img.unlockFocus()
        return img
    }

    /// 自检：不碰真实屏幕，验证"导出图片 + 贴图窗口"这两条链路
    func selfTest() {
        guard let screen = NSScreen.main else { exit(2) }
        let size = screen.frame.size
        let scale = screen.backingScaleFactor
        let img = demoImage(size: size, scale: scale)
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { exit(3) }
        let shot = ScreenShot(screen: screen, cg: cg, image: img, pixelated: img,
                              sampler: PixelSampler(cg: cg), scale: scale)
        let view = OverlayView(shot: shot, controller: self)
        view.frame = NSRect(origin: .zero, size: size)
        let r = NSRect(x: 300, y: 240, width: 420, height: 300)
        view.startDemo(rect: r)
        guard let out = view.renderResult(),
              let outCG = out.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            print("SELFTEST renderResult FAILED"); exit(4)
        }
        let rep = NSBitmapImageRep(cgImage: outCG)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: "/tmp/SnipSpot-selftest.png"))
        }
        print("SELFTEST export ok: \(outCG.width)x\(outCG.height) px  expected \(Int(r.width * scale))x\(Int(r.height * scale))")
        let pin = PinWindow(image: out, origin: NSPoint(x: 100, y: 100), group: 0)
        pin.orderFront(nil)
        print("SELFTEST pin windows: \(PinWindow.all.count)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            pin.close()
            print("SELFTEST done")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
        }
    }

    // MARK: - 自定义截屏：鼠标所在屏幕直接存成文件，不弹工具栏

    func quickSave(ignoringDelay: Bool = false) {
        guard !active else { return }
        if !ignoringDelay, Settings.captureDelay > 0 {
            let secs = Settings.captureDelay
            Toast.show("\(secs) 秒后截取整屏…")
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(secs)) {
                self.quickSave(ignoringDelay: true)
            }
            return
        }
        guard ScreenCapturer.hasPermission() else {
            ScreenCapturer.requestPermission()
            return
        }
        let mouse = NSEvent.mouseLocation
        let target = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        Task {
            var shots = (try? await ScreenCapturer.captureAll()) ?? []
            if shots.isEmpty { shots = ScreenCapturer.captureFallback() }
            guard let shot = shots.first(where: { $0.screen === target }) ?? shots.first else {
                self.fail("屏幕捕获失败：请检查“屏幕录制”权限。")
                return
            }
            let image = NSImage(cgImage: shot.cg, size: shot.screen.frame.size)
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            let rep = NSBitmapImageRep(cgImage: cg)
            guard let data = rep.representation(using: .png, properties: [:]) else { return }
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd-HHmmss"
            let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
            let url = folder.appendingPathComponent("SnipSpot-\(fmt.string(from: Date())).png")
            try? data.write(to: url)
            History.add(image)
            NSSound(named: "Tink")?.play()
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([image])
            Toast.show("整屏已保存并复制：\(url.lastPathComponent)")
            print("快速截屏已保存：\(url.path)")
        }
    }

    /// 调试：模拟选中一块区域并导出，用来检查导出结果是否翻转/错位
    func debugExport() {
        guard let w = windows.first, let v = w.contentView as? OverlayView else { return }
        v.debugSelect(NSRect(x: 300, y: 200, width: 600, height: 400))
        print("screen.frame=\(String(describing: v.shot.screen.frame)) bounds=\(v.bounds) cg=\(v.shot.cg.width)x\(v.shot.cg.height) scale=\(v.shot.scale)")
        v.debugAnnotate()
        if let img = v.renderResult(),
           let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let rep = NSBitmapImageRep(cgImage: cg)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: "/tmp/export-test.png"))
                print("导出 /tmp/export-test.png  \(cg.width)x\(cg.height)")
            }
        }
    }

    func cancel() {
        teardown()
    }

    func finish(message: String?) {
        teardown()
        if let message { Toast.show(message) }
    }

    func hideOverlaysForPanel() {
        windows.forEach { $0.orderOut(nil) }
    }

    private func popCursor() {
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }

    func overlayClosed(_ window: OverlayWindow) {
        windows.removeAll { $0 === window }
        if windows.isEmpty {
            popCursor()
            active = false
        }
    }

    private func teardown() {
        let list = windows
        windows.removeAll()
        list.forEach { $0.orderOut(nil) }
        popCursor()
        active = false
    }

    private func fail(_ text: String) {
        teardown()
        let alert = NSAlert()
        alert.messageText = "截图失败"
        alert.informativeText = text
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    func showPermissionAlert() {
        active = false
        let alert = NSAlert()
        alert.messageText = "需要“屏幕录制”权限"
        alert.informativeText = "macOS 要求截屏程序获得屏幕录制权限。请在“系统设置 → 隐私与安全性 → 屏幕录制”中勾选 SnipSpot（勾选后需退出并重新打开程序），然后再试一次。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}