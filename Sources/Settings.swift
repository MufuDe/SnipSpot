import AppKit

/// 用户偏好（持久化在 UserDefaults）
enum Settings {
    /// 总开关：所有屏上提示（气泡 / 提示条 / 首次使用说明）
    static var hintsEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: "hintsEnabled") == nil { return true }
            return UserDefaults.standard.bool(forKey: "hintsEnabled")
        }
        set { UserDefaults.standard.set(newValue, forKey: "hintsEnabled") }
    }

    static var shownPinDoubleClickTip: Bool {
        get { UserDefaults.standard.bool(forKey: "shownPinDoubleClickTip") }
        set { UserDefaults.standard.set(newValue, forKey: "shownPinDoubleClickTip") }
    }

    /// 最近捕获里显示多少条（1...100，默认 10）
    static var recentCount: Int {
        get {
            let v = UserDefaults.standard.object(forKey: "recentCount") as? Int ?? 10
            return min(100, max(1, v))
        }
        set { UserDefaults.standard.set(min(100, max(1, newValue)), forKey: "recentCount") }
    }

    /// 延时捕获：0 表示无延时，其余为秒
    static var captureDelay: Int {
        get { UserDefaults.standard.object(forKey: "captureDelay") as? Int ?? 0 }
        set { UserDefaults.standard.set(max(0, newValue), forKey: "captureDelay") }
    }

    /// 上一次框选的区域（屏幕坐标，Cocoa 左下原点）
    static var lastRegion: [String: CGFloat]? {
        get { UserDefaults.standard.dictionary(forKey: "lastRegion") as? [String: CGFloat] }
        set { UserDefaults.standard.set(newValue, forKey: "lastRegion") }
    }

    static func saveLastRegion(_ rect: NSRect) {
        lastRegion = ["x": rect.minX, "y": rect.minY, "w": rect.width, "h": rect.height]
    }

    static var lastRegionRect: NSRect? {
        guard let d = lastRegion, let x = d["x"], let y = d["y"],
              let w = d["w"], let h = d["h"], w > 4, h > 4 else { return nil }
        return NSRect(x: x, y: y, width: w, height: h)
    }
}

/// 轻量提示气泡：无边框、不可交互、几秒后淡出
enum Toast {

    private static var alive: [ToastWindow] = []

    /// 调试用：当前存活的提示窗数量
    static var debugWindowCount: Int { alive.count }

    /// - Parameters:
    ///   - point: 屏幕坐标（左下原点）；传 nil 则显示在当前屏幕下方居中
    ///   - duration: 显示时长
    static func show(_ text: String, near point: NSPoint? = nil, duration: TimeInterval = 2.6) {
        guard Settings.hintsEnabled, !text.isEmpty else { return }
        let w = ToastWindow(text: text)
        var origin: NSPoint
        if let p = point {
            origin = NSPoint(x: p.x - w.frame.width / 2, y: p.y - w.frame.height - 12)
        } else {
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
            origin = NSPoint(x: screen.visibleFrame.midX - w.frame.width / 2,
                             y: screen.visibleFrame.minY + 96)
        }
        // 不出屏幕
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(origin) }) ?? NSScreen.main {
            origin.x = max(screen.visibleFrame.minX + 8,
                           min(origin.x, screen.visibleFrame.maxX - w.frame.width - 8))
            origin.y = max(screen.visibleFrame.minY + 8,
                           min(origin.y, screen.visibleFrame.maxY - w.frame.height - 8))
        }
        w.setFrameOrigin(origin)
        alive.append(w)
        w.alphaValue = 0
        w.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            w.animator().alphaValue = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                w.animator().alphaValue = 0
            }, completionHandler: {
                w.orderOut(nil)
                alive.removeAll { $0 === w }
            })
        }
    }
}

final class ToastWindow: NSWindow {

    init(text: String) {
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let size = NSSize(width: ceil(textSize.width) + 32, height: ceil(textSize.height) + 18)
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let view = ToastView(text: text, font: font)
        view.frame = NSRect(origin: .zero, size: size)
        contentView = view
    }
}

private final class ToastView: NSView {
    private let text: String
    private let font: NSFont

    init(text: String, font: NSFont) {
        self.text = text
        self.font = font
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                              xRadius: 9, yRadius: 9)
        NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.90).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.12).setStroke()
        bg.lineWidth = 1
        bg.stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                                            y: (bounds.height - size.height) / 2),
                                withAttributes: attrs)
    }
}