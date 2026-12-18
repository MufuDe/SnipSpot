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

    /// 贴图是否带阴影（默认开）。单张贴图可以在右键菜单里单独关掉
    static var pinShadow: Bool {
        get {
            if UserDefaults.standard.object(forKey: "pinShadow") == nil { return true }
            return UserDefaults.standard.bool(forKey: "pinShadow")
        }
        set { UserDefaults.standard.set(newValue, forKey: "pinShadow") }
    }

    /// 贴图缩略图（图比屏幕大时的迷你导航，默认开）；只在鼠标移上去/刚缩放完时出现
    static var pinMinimap: Bool {
        get {
            if UserDefaults.standard.object(forKey: "pinMinimap") == nil { return true }
            return UserDefaults.standard.bool(forKey: "pinMinimap")
        }
        set { UserDefaults.standard.set(newValue, forKey: "pinMinimap") }
    }

    /// OCR 结果是否保留原来的换行（默认保留）。关掉就按行尾标点合并成段落
    static var ocrKeepLineBreaks: Bool {
        get {
            if UserDefaults.standard.object(forKey: "ocrKeepLineBreaks") == nil { return true }
            return UserDefaults.standard.bool(forKey: "ocrKeepLineBreaks")
        }
        set { UserDefaults.standard.set(newValue, forKey: "ocrKeepLineBreaks") }
    }

    /// OCR 识别完是否自动写进剪贴板（默认开）
    static var ocrAutoCopy: Bool {
        get {
            if UserDefaults.standard.object(forKey: "ocrAutoCopy") == nil { return true }
            return UserDefaults.standard.bool(forKey: "ocrAutoCopy")
        }
        set { UserDefaults.standard.set(newValue, forKey: "ocrAutoCopy") }
    }

    /// 保存对话框是否沿用上次存到的目录（关掉就每次从默认目录重新选）
    /// 历史面板上次停在哪个筛选（0 全部 / 1 原图 / 2 已标注）
    static var historyFilter: Int {
        get { min(2, max(0, UserDefaults.standard.object(forKey: "historyFilter") as? Int ?? 0)) }
        set { UserDefaults.standard.set(min(2, max(0, newValue)), forKey: "historyFilter") }
    }

    /// 历史面板上次的搜索词（空 = 不过滤）
    /// 面板排序：0 时间新→旧 / 1 时间旧→新 / 2 大小大→小 / 3 大小小→大 / 4 名称
    /// 历史裁剪规则：条数上限（默认 100）
    static var historyMaxCount: Int {
        get { max(1, UserDefaults.standard.object(forKey: "historyMaxCount") as? Int ?? 100) }
        set { UserDefaults.standard.set(max(1, newValue), forKey: "historyMaxCount") }
    }

    /// 历史占用上限（MB，默认 300；0 = 不限）
    static var historyMaxMB: Int {
        get { max(0, UserDefaults.standard.object(forKey: "historyMaxMB") as? Int ?? 300) }
        set { UserDefaults.standard.set(max(0, newValue), forKey: "historyMaxMB") }
    }

    /// 只保留最近 N 天（0 = 不限）
    static var historyKeepDays: Int {
        get { max(0, UserDefaults.standard.object(forKey: "historyKeepDays") as? Int ?? 0) }
        set { UserDefaults.standard.set(max(0, newValue), forKey: "historyKeepDays") }
    }

    /// 带标签的条目不参与自动裁剪（默认开：挑出来的东西不该被顺手删掉）
    static var historyProtectTagged: Bool {
        get {
            if UserDefaults.standard.object(forKey: "historyProtectTagged") == nil { return true }
            return UserDefaults.standard.bool(forKey: "historyProtectTagged")
        }
        set { UserDefaults.standard.set(newValue, forKey: "historyProtectTagged") }
    }

    /// 是否按上面的规则定时自动清理（默认开）
    static var historyAutoPrune: Bool {
        get {
            if UserDefaults.standard.object(forKey: "historyAutoPrune") == nil { return true }
            return UserDefaults.standard.bool(forKey: "historyAutoPrune")
        }
        set { UserDefaults.standard.set(newValue, forKey: "historyAutoPrune") }
    }

    /// 自动清理间隔（小时，0 = 不跑；默认 6）
    static var historyPruneHours: Int {
        get {
            if UserDefaults.standard.object(forKey: "historyPruneHours") == nil { return 6 }
            return max(0, UserDefaults.standard.integer(forKey: "historyPruneHours"))
        }
        set { UserDefaults.standard.set(max(0, newValue), forKey: "historyPruneHours") }
    }

    /// 上次自动清理的时间（1970 秒；0 = 从没跑过）
    static var historyLastPruneAt: Double {
        get { UserDefaults.standard.double(forKey: "historyLastPruneAt") }
        set { UserDefaults.standard.set(newValue, forKey: "historyLastPruneAt") }
    }

    /// 上次自动清理删了几张
    static var historyLastPruneCount: Int {
        get { UserDefaults.standard.integer(forKey: "historyLastPruneCount") }
        set { UserDefaults.standard.set(newValue, forKey: "historyLastPruneCount") }
    }

    /// 历史面板上次停在的滚动位置（重新打开时还原）
    static var historyScrollY: Double {
        get { UserDefaults.standard.double(forKey: "historyScrollY") }
        set { UserDefaults.standard.set(newValue, forKey: "historyScrollY") }
    }

    /// 多标签筛选（取交集），关面板再开还在
    /// 标签配色：tag -> 调色板 key（blue/green/…）；没记就按名字哈希取一个固定的
    static var tagColors: [String: String] {
        get { (UserDefaults.standard.dictionary(forKey: "tagColors") as? [String: String]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "tagColors") }
    }

    static var historyTags: [String] {
        get { UserDefaults.standard.stringArray(forKey: "historyTags") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "historyTags") }
    }

    static var historySort: Int {
        get { min(4, max(0, UserDefaults.standard.object(forKey: "historySort") as? Int ?? 0)) }
        set { UserDefaults.standard.set(min(4, max(0, newValue)), forKey: "historySort") }
    }

    static var historySearch: String {
        get { UserDefaults.standard.string(forKey: "historySearch") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "historySearch") }
    }

    /// 最近搜索过的词（最新的在前，最多 5 条）
    static var recentSearches: [String] {
        get { UserDefaults.standard.stringArray(forKey: "recentSearches") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.prefix(5)), forKey: "recentSearches") }
    }

    /// 记一条搜索词：空的丢掉、重复的提到最前面
    static func noteSearch(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        var list = recentSearches.filter { $0 != t }
        list.insert(t, at: 0)
        recentSearches = list
    }

    /// 原图备份（history/原始/）是否永久保留：默认 false = 跟着历史裁剪一起清
    static var keepOriginals: Bool {
        get { UserDefaults.standard.bool(forKey: "keepOriginals") }
        set { UserDefaults.standard.set(newValue, forKey: "keepOriginals") }
    }

    static var rememberSaveDir: Bool {
        get {
            if UserDefaults.standard.object(forKey: "rememberSaveDir") == nil { return true }
            return UserDefaults.standard.bool(forKey: "rememberSaveDir")
        }
        set { UserDefaults.standard.set(newValue, forKey: "rememberSaveDir") }
    }

    /// 上一次存文件所在的目录（绝对路径）
    static var lastSaveDir: String? {
        get { UserDefaults.standard.string(forKey: "lastSaveDir") }
        set {
            if let newValue, !newValue.isEmpty {
                UserDefaults.standard.set(newValue, forKey: "lastSaveDir")
            } else {
                UserDefaults.standard.removeObject(forKey: "lastSaveDir")
            }
        }
    }

    /// 菜单栏里被用户关掉的项（有快捷键的项永远显示，不参与这个集合）
    static var hiddenMenuItems: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "hiddenMenuItems") ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "hiddenMenuItems") }
    }

    /// 这一项现在该不该出现在菜单里
    static func isMenuVisible(_ id: String) -> Bool {
        if let item = MenuCatalog.item(id), item.shortcut != nil { return true }
        return !hiddenMenuItems.contains(id)
    }

    static func setMenuVisible(_ id: String, _ visible: Bool) {
        if let item = MenuCatalog.item(id), item.shortcut != nil { return }
        var set = hiddenMenuItems
        if visible { set.remove(id) } else { set.insert(id) }
        hiddenMenuItems = set
    }

    /// 整组开关
    static func setSectionVisible(_ key: String, _ visible: Bool) {
        guard let section = MenuCatalog.sections.first(where: { $0.key == key }) else { return }
        for item in section.items where item.shortcut == nil {
            setMenuVisible(item.id, visible)
        }
    }

    static func isSectionVisible(_ key: String) -> Bool {
        guard let section = MenuCatalog.sections.first(where: { $0.key == key }) else { return true }
        return section.items.filter { $0.shortcut == nil }.allSatisfy { isMenuVisible($0.id) }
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

/// 保存对话框的「上次存哪」：开了记住就用上次的目录，否则用调用方给的默认目录
enum SaveDir {
    /// 上次的目录（目录已经不在了就当作没有）
    static var last: URL? {
        guard Settings.rememberSaveDir,
              let p = Settings.lastSaveDir, !p.isEmpty else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { return nil }
        return URL(fileURLWithPath: p, isDirectory: true)
    }

    /// 开对话框前调：把目录指向上次存的地方
    static func apply(to panel: NSSavePanel, fallback: URL?) {
        panel.directoryURL = last ?? fallback
    }

    /// 存成功后调：记下这次存到哪
    static func note(_ url: URL?) {
        guard Settings.rememberSaveDir, let url else { return }
        Settings.lastSaveDir = url.deletingLastPathComponent().path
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
/// 缩放百分比小标：跟着缩放动作出现，停手一会儿自己淡出。
enum ZoomBadge {

    private static var win: ZoomBadgeWindow?
    private static var timer: Timer?
    /// 角标贴在哪个窗口上（屏幕坐标）；窗口被拖走时按它重新摆
    private static var anchorRect: NSRect?

    /// 窗口移动时把正在显示的角标重新贴到它的上沿（贴图拖动 / 缩放都会走这里）
    static func follow(_ rect: NSRect) {
        guard let w = win, w.isVisible, w.alphaValue > 0.01, anchorRect != nil else { return }
        anchorRect = rect
        place(w, anchor: rect)
    }

    private static func place(_ w: ZoomBadgeWindow, anchor a: NSRect) {
        let size = w.frame.size
        var p = NSPoint(x: a.midX - size.width / 2, y: a.maxY - size.height - 10)
        let host = NSScreen.screens.first(where: { $0.frame.intersects(a) }) ?? NSScreen.main
        if let screen = host {
            // 用 visibleFrame：贴图顶到菜单栏时角标要落在菜单栏下面，别压到菜单栏上
            let vf = screen.visibleFrame
            p.x = max(vf.minX + 6, min(p.x, vf.maxX - size.width - 6))
            if p.y + size.height + 6 > vf.maxY {
                // 上面顶到菜单栏：贴图下面还有地方就翻到下方（win 同一套），
                // 都没有（贴图铺满整屏）就老老实实贴着菜单栏下面，别甩到屏幕最底
                if a.minY - vf.minY > size.height + 30 {
                    p.y = a.minY - size.height - 10
                } else {
                    p.y = vf.maxY - size.height - 6
                }
            }
            p.y = max(vf.minY + 6, min(p.y, vf.maxY - size.height - 6))
        }
        w.setFrameOrigin(p)
    }

    /// - Parameter anchor: 正在缩放的那个窗口（屏幕坐标），角标贴在它上沿中间，不会乱飘
    static func show(percent: Int, anchor: NSRect? = nil) {
        let text = "\(percent)%"
        if win == nil { win = ZoomBadgeWindow() }
        guard let w = win else { return }
        w.setText(text)

        anchorRect = anchor
        if let a = anchor {
            place(w, anchor: a)
        } else {
            let size = w.frame.size
            var p = NSPoint(x: NSEvent.mouseLocation.x - size.width / 2,
                            y: NSEvent.mouseLocation.y + 26)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
                p.x = max(screen.frame.minX + 6, min(p.x, screen.frame.maxX - size.width - 6))
                p.y = max(screen.frame.minY + 6, min(p.y, screen.frame.maxY - size.height - 6))
            }
            w.setFrameOrigin(p)
        }
        w.alphaValue = 1
        w.orderFrontRegardless()

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { _ in
            guard let w = win else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                w.animator().alphaValue = 0
            }, completionHandler: {
                w.orderOut(nil)
            })
        }
        RunLoop.main.add(timer!, forMode: .common)
    }
}

final class ZoomBadgeWindow: NSWindow {
    private let label = ZoomBadgeView(frame: NSRect(x: 0, y: 0, width: 64, height: 26))

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 64, height: 26),
                   styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        // 截图覆盖层在屏蔽级别，角标必须比它更高才看得见
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        contentView = label
    }

    func setText(_ t: String) {
        label.text = t
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        let w = max(48, (t as NSString).size(withAttributes: [.font: font]).width + 22)
        setFrame(NSRect(origin: frame.origin, size: NSSize(width: w, height: 26)), display: true)
        label.frame = NSRect(x: 0, y: 0, width: w, height: 26)
        label.needsDisplay = true
    }
}

final class ZoomBadgeView: NSView {
    var text = "100%"
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 0.88).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.12).setStroke()
        bg.lineWidth = 1
        bg.stroke()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let ts = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: (bounds.width - ts.width) / 2,
                                            y: (bounds.height - ts.height) / 2),
                                withAttributes: attrs)
    }
}
