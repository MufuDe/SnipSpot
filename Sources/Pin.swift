import AppKit

final class PinWindow: NSWindow, NSWindowDelegate {

    static var all: [PinWindow] = []
    /// 当前"选中"的贴图（点一下即可选中，按空格回到编辑工具栏）
    static weak var selected: PinWindow?

    private(set) var image: NSImage
    fileprivate(set) var groupIndex: Int
    private var minimap: PinMinimapWindow?
    /// 鼠标是否在贴图上；缩略图只在悬停或刚缩放完这一会儿出现，别一直挡着图
    private var hovering = false
    private var minimapUntil = Date.distantPast
    private var minimapTimer: Timer?
    /// 贴图被整体隐藏/换组时，缩略图也得跟着藏
    var minimapAllowed = true
    /// 一层撤销：上一次编辑之前的画面。⌘Z 在两次之间来回切，不做多层历史。
    private var undoImage: NSImage?
    /// 这张图在贴图上被标注过（菜单里标「已标注」，也决定第一次标注时备份原图）
    var hasEdits = false
    var canUndoEdit: Bool { undoImage != nil }

    /// 这张图对应截屏历史里的哪个文件（用来记住位置/阴影，点「最近捕获」时原样贴回）
    var historyKey: String? {
        didSet { saveState() }
    }

    /// 这张贴图是否带阴影：默认跟随全局设置，右键可以单独改
    var showsShadow = true {
        didSet {
            guard showsShadow != oldValue else { return }
            hasShadow = showsShadow
            // 透明无边框窗口改 hasShadow 后，系统不一定立刻重算合成，手动催一下
            invalidateShadow()
            contentView?.needsDisplay = true
            displayIfNeeded()
            orderFront(nil)
            saveState()
        }
    }

    var isSelected = false {
        didSet { contentView?.needsDisplay = true }
    }

    func select() {
        if PinWindow.selected !== self {
            PinWindow.selected?.isSelected = false
            PinWindow.selected = self
        }
        isSelected = true
    }

    /// 以光标所在位置为锚点缩放：光标下面那块画面不动
    func zoom(by factor: CGFloat, anchorInView p: NSPoint) {
        let old = frame
        guard old.width > 1, old.height > 1 else { return }
        let screenW = (screen ?? NSScreen.main)?.frame.width ?? old.width
        let maxW = max(screenW * 2.5, image.size.width * 2)
        var newW = old.width * factor
        newW = min(maxW, max(60, newW))
        let k = newW / old.width
        let newH = old.height * k
        // PinView 是 flipped：p.y 从上往下量
        let fx = min(1, max(0, p.x / old.width))
        let fy = min(1, max(0, p.y / old.height))
        let anchorX = old.minX + fx * old.width
        let anchorY = old.maxY - fy * old.height
        let newFrame = NSRect(x: anchorX - fx * newW,
                              y: anchorY - (1 - fy) * newH,
                              width: newW, height: newH)
        setFrame(newFrame, display: true)
        contentView?.frame = NSRect(origin: .zero, size: NSSize(width: newW, height: newH))
        pulseMinimap()

        // 像素不变，只是显示大小变了，所以告诉用户现在的缩放比例
        let px = image.representations.first?.pixelsWide ?? Int(image.size.width * 2)
        if px > 0 {
            let shown = newW * ((screen ?? NSScreen.main)?.backingScaleFactor ?? 2)
            ZoomBadge.show(percent: Int((shown / CGFloat(px) * 100).rounded()), anchor: frame)
        }

        // 光标下那块画面应该不动：把同一个相对位置在新框里重算一遍，写进日志对账
        let afterAnchor = NSPoint(x: newFrame.minX + fx * newW, y: newFrame.maxY - fy * newH)
        logGeometry("滚轮缩放", label: "光标点",
                    before: NSPoint(x: anchorX, y: anchorY), after: afterAnchor)
    }

    /// 现在显示为原图像素的百分之几（和缩放角标同一口径）
    var displayPercent: Int {
        let scale = screen?.backingScaleFactor ?? 2
        let pixels = image.representations.first?.pixelsWide ?? Int(image.size.width * 2)
        guard pixels > 0 else { return 100 }
        let shown = frame.width * scale
        return Int((shown / CGFloat(pixels) * 100).rounded())
    }

    /// 原图的真实像素尺寸（retina 图上 image.size 是 point，不是 px）
    var imagePixels: NSSize {
        if let rep = image.representations.first {
            return NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
        let scale = screen?.backingScaleFactor ?? 2
        return NSSize(width: image.size.width * scale, height: image.size.height * scale)
    }

    /// 几何变化写一行日志。字段与 Windows 端 `AfterGeometryChange` 对齐，
    /// 唯一差别是 mac 没有独立的 zoom 值（显示尺寸就是窗口尺寸），所以只有一个「实测 %」。
    private func logGeometry(_ reason: String, label: String, before: NSPoint, after: NSPoint) {
        let moved = abs(after.x - before.x) >= 0.5 || abs(after.y - before.y) >= 0.5
        let px = imagePixels
        Log.write("贴图几何变化 · \(reason)"
                 + " · \(label) \(Int(before.x)),\(Int(before.y)) → \(Int(after.x)),\(Int(after.y))"
                 + "（\(moved ? "被移动" : "不变")）"
                 + " · 实测 \(displayPercent)%"
                 + " · 显示 \(Int(frame.width))×\(Int(frame.height))"
                 + " · 原图 \(Int(px.width))×\(Int(px.height)) px")
    }

    var debugMinimapFrame: NSRect? { (minimap?.isVisible ?? false) ? minimap?.frame : nil }
    func debugZoom(_ factor: CGFloat) {
        zoom(by: factor, anchorInView: NSPoint(x: frame.width * 0.5, y: frame.height * 0.15))
    }

    /// 放大到超出屏幕时，在贴图旁边挂一张缩略图，标出当前能看到的范围
    func setHovering(_ on: Bool) {
        hovering = on
        updateMinimap()
    }

    /// 缩放/拖动后让缩略图亮一下，1.3 秒后自动收起
    func pulseMinimap() {
        minimapUntil = Date().addingTimeInterval(1.3)
        updateMinimap()
        minimapTimer?.invalidate()
        minimapTimer = Timer.scheduledTimer(withTimeInterval: 1.35, repeats: false) { [weak self] _ in
            self?.updateMinimap()
        }
        RunLoop.main.add(minimapTimer!, forMode: .common)
    }

    func updateMinimap() {
        guard minimapAllowed, Settings.pinMinimap else { minimap?.orderOut(nil); return }
        guard hovering || Date() < minimapUntil else { minimap?.orderOut(nil); return }
        guard let scr = screen ?? NSScreen.main else { return }
        let vf = scr.visibleFrame
        let oversized = frame.width > vf.width - 2 || frame.height > vf.height - 2
        if !oversized {
            minimap?.orderOut(nil)
            return
        }
        if minimap == nil { minimap = PinMinimapWindow(image: image) }
        minimap?.update(image: image, pinFrame: frame, screen: scr)
        minimap?.orderFront(nil)
    }

    /// 重新编辑后替换内容：保持左上角不动，尺寸跟着新画面走。
    /// remember=true 时把替换前的画面存进一层撤销槽（撤销自己调用时传 false，避免自己覆盖自己）。
    /// reason 只影响日志措辞：编辑回写 / 撤销编辑，方便在 events.log 里分清这两条路径
    func setImage(_ img: NSImage, remember: Bool = true, reason: String = "编辑回写") {
        let before = NSPoint(x: frame.minX, y: frame.maxY)
        // 第一次在这张图上动笔：先把没改过的文件留一份，之后想找回原图才有得找
        if !hasEdits, let key = historyKey { History.backupOriginal(key: key) }
        if remember { undoImage = image }
        image = img
        (contentView as? PinView)?.image = img
        contentView?.needsDisplay = true
        var size = img.size
        if size.width < 20 || size.height < 20 { size = NSSize(width: 20, height: 20) }
        if abs(frame.width - size.width) > 0.5 || abs(frame.height - size.height) > 0.5 {
            let top = frame.maxY
            setFrame(NSRect(x: frame.minX, y: top - size.height, width: size.width, height: size.height),
                     display: true)
            contentView?.frame = NSRect(origin: .zero, size: size)
        }
        updateMinimap()
        logGeometry(reason, label: "左上角", before: before,
                    after: NSPoint(x: frame.minX, y: frame.maxY))
        // 标完就把画面写回这条历史：不然关掉之后「最近捕获」贴回来的是没标注的原图
        hasEdits = true
        if let key = historyKey, History.replace(img, at: key) {
            saveState()
            Log.write("贴图回写历史 · \(key) · \(reason)")
        }
    }

    /// ⌘Z：在「这次编辑」和「上一次画面」之间来回切。
    /// 只留一层是有意的——贴图是看东西用的，不是绘图软件，堆历史反而难找。
    @discardableResult
    func undoEdit() -> Bool {
        guard let prev = undoImage else {
            Toast.show("这张贴图还没有可撤销的编辑", near: NSPoint(x: frame.midX, y: frame.minY - 30))
            return false
        }
        let current = image
        setImage(prev, remember: false, reason: "撤销编辑")
        undoImage = current
        Toast.show("已退回上一次编辑 · 再按 ⌘Z 可换回来",
                   near: NSPoint(x: frame.midX, y: frame.minY - 30))
        return true
    }

    /// - Parameter displaySize: 指定的显示尺寸（重新贴图时按上次缩放还原）；nil 就用原图 1:1
    init(image: NSImage, origin: NSPoint, group: Int, screen: NSScreen? = nil, displaySize: NSSize? = nil) {
        self.image = image
        self.groupIndex = group
        var size = displaySize ?? image.size
        let natural = image.size
        if size.width < 10 || size.height < 10 { size = NSSize(width: 10, height: 10) }
        // 指定尺寸只接受「合理范围」：不小于 60×40pt 就认，太小的当作存档坏了，回到 1:1
        // （放大上限交给下面的屏幕适配和 zoom(by:) 那一套 ±范围，跟 win 的 ClampZoom 对得上）
        if displaySize != nil, size.width < 60 || size.height < 40 {
            size = natural
        }
        // 只在比整块屏幕还大（比如多屏拼图）时才等比缩小，保证贴图与原区域一样大、位置一致
        let host = screen ?? NSScreen.screens.first { $0.frame.contains(origin) } ?? NSScreen.main
        if let host {
            let k = min(1, min(host.frame.width / size.width, host.frame.height / size.height))
            if k < 1 { size = NSSize(width: size.width * k, height: size.height * k) }
        }
        super.init(contentRect: NSRect(origin: origin, size: size),
                   styleMask: .borderless, backing: .buffered, defer: false)
        // 我们自己用 PinWindow.all 持有引用；关窗时不能让 AppKit 再 release 一次，
        // 否则会发生 over-release，关贴图窗口直接崩进程。
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        showsShadow = Settings.pinShadow
        hasShadow = showsShadow
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        let view = PinView(image: image)
        view.frame = NSRect(origin: .zero, size: size)
        contentView = view
        delegate = self
        PinWindow.all.append(self)
        Log.write("贴图建立 · 原图 \(Int(imagePixels.width))×\(Int(imagePixels.height)) px"
                 + " · 显示 \(Int(size.width))×\(Int(size.height))"
                 + " · 实测 \(displayPercent)%"
                 + " · 落在 \(Int(origin.x)),\(Int(origin.y))")
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 把「贴在哪、多大、带不带阴影」记到这张图对应的历史记录上
    func saveState() {
        guard let key = historyKey else { return }
        PinRecords.save(key, origin: frame.origin, shadow: showsShadow, size: frame.size,
                        edited: hasEdits)
    }

    /// 菜单栏总开关：改默认值，并把屏幕上的贴图一起改过来
    static func applyShadowToAll(_ on: Bool) {
        Settings.pinShadow = on
        for pin in PinWindow.all { pin.showsShadow = on }
    }

    func windowDidResignKey(_ notification: Notification) {
        if PinWindow.selected === self {
            isSelected = false
            PinWindow.selected = nil
        }
    }

    func windowDidMove(_ notification: Notification) {
        updateMinimap()
        // 缩放角标正显示着的时候窗口被拖走，角标要跟着贴在上沿，不能留在原地
        ZoomBadge.follow(frame)

        // 拖到所有屏幕之外就拽回来（和 Windows 端 KeepOnScreen 同一口径）。
        // 拖动过程中系统正拿着这次拖动，抢 frame 会打架，所以等松手再纠正。
        guard !keepFixing else { return }
        if NSEvent.pressedMouseButtons == 0 {
            keepTimer?.invalidate(); keepTimer = nil
            keepOnScreenIfNeeded()
        } else {
            keepTimer?.invalidate()
            keepTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                self?.keepTimer = nil
                self?.keepOnScreenIfNeeded()
            }
            RunLoop.main.add(keepTimer!, forMode: .common)
        }
    }

    private var keepTimer: Timer?
    private var keepFixing = false

    /// 整张贴图被拖到所有屏幕之外时，拽回离它最近的那块屏，留 40pt 可见。
    /// 只在真的需要纠正时写一行日志——正常拖动不记，否则滚轮拖两下日志就爆了。
    func keepOnScreenIfNeeded() {
        let f = frame
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        if screens.contains(where: { $0.visibleFrame.intersects(f) }) { return }

        var best = screens[0]
        var bestD = CGFloat.greatestFiniteMagnitude
        for s in screens {
            let vf = s.visibleFrame
            let dx = max(0, max(vf.minX - f.maxX, f.minX - vf.maxX))
            let dy = max(0, max(vf.minY - f.maxY, f.minY - vf.maxY))
            let d = dx * dx + dy * dy
            if d < bestD { bestD = d; best = s }
        }
        let vf = best.visibleFrame
        let keep: CGFloat = 40
        // 和 Windows 一致：只把一头拉回可见区，其余保持贴着边缘的姿态
        let x = max(vf.minX - f.width + keep, min(vf.maxX - keep, f.minX))
        let y = max(vf.minY - f.height + keep, min(vf.maxY - keep, f.minY))
        guard x != f.minX || y != f.minY else { return }

        keepFixing = true
        setFrame(NSRect(x: x, y: y, width: f.width, height: f.height), display: true)
        keepFixing = false
        updateMinimap()
        Log.write("贴图被拽回屏内 · 从 \(Int(f.minX)),\(Int(f.minY)) 到 \(Int(x)),\(Int(y))"
                  + " · 屏 \(best.localizedName)")
    }

    func windowWillClose(_ notification: Notification) {
        minimapTimer?.invalidate()
        minimapTimer = nil
        keepTimer?.invalidate()
        keepTimer = nil
        saveState()
        minimap?.orderOut(nil)
        minimap = nil
        PinWindow.all.removeAll { $0 === self }
    }
}

final class PinView: NSView {
    var image: NSImage

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        // 贴图不做圆角：直角裁切，画面跟截图原区域一模一样
        let path = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
        path.addClip()
        ImageDraw.upright(image, in: bounds)
        if (window as? PinWindow)?.isSelected == true {
            NSColor.controlAccentColor.withAlphaComponent(0.95).setStroke()
            let border = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            border.lineWidth = 2
            border.stroke()
        } else {
            NSColor.white.withAlphaComponent(0.25).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { window?.close(); return }
        // 空格：把这张贴图放回编辑状态（重新显示标注工具栏）
        if event.keyCode == 49, let pin = window as? PinWindow {
            CaptureController.shared.editPin(pin)
            return
        }
        if event.modifierFlags.contains(.command),
           let key = event.charactersIgnoringModifiers?.lowercased() {
            if key == "z" { (window as? PinWindow)?.undoEdit(); return }
            if key == "c" { copyToPasteboard(); return }
            if key == "s" { saveImage(); return }
        }
        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let w = window as? PinWindow else { return }
        let raw = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 3
        guard abs(raw) > 0.01 else { return }
        // 鼠标在图上，就以鼠标箭头为中心缩放
        w.zoom(by: 1 + raw * 0.012, anchorInView: convert(event.locationInWindow, from: nil))
    }

    override func magnify(with event: NSEvent) {
        guard let w = window as? PinWindow else { return }
        w.zoom(by: 1 + event.magnification, anchorInView: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        // 双击关闭贴图
        if event.clickCount >= 2 {
            window?.close()
            return
        }
        (window as? PinWindow)?.select()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)

        // 按住变抓手、松手回张开的手：和系统里拖窗口的手感一致。
        // performDrag 是同步的（拖动期间一直阻塞在这里），所以 push/pop 天然配对；
        // closedHandPushed 只是防止异常路径重复 push 把光标栈搞乱。
        if !closedHandPushed {
            closedHandPushed = true
            NSCursor.closedHand.push()
        }
        window?.performDrag(with: event)
        if closedHandPushed {
            closedHandPushed = false
            NSCursor.pop()
        }
    }

    private var closedHandPushed = false

    /// 停在贴图上时是「张开的手」，表示这块能被拖走；拖动时换成握紧的手。
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds,
                               options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        trackingArea = t
    }

    override func mouseEntered(with event: NSEvent) { (window as? PinWindow)?.setHovering(true) }
    override func mouseExited(with event: NSEvent) { (window as? PinWindow)?.setHovering(false) }

    /// 右键菜单：抽出来方便调试时逐项核对
    func buildContextMenu() -> NSMenu {
        let pin = window as? PinWindow
        let menu = NSMenu()
        menu.addItem(withTitle: "复制图片", action: #selector(copyToPasteboard), keyEquivalent: "c").target = self
        menu.addItem(withTitle: "保存为 PNG…", action: #selector(saveImage), keyEquivalent: "s").target = self
        let editItem = menu.addItem(withTitle: "编辑这张（空格）", action: #selector(editThisPin), keyEquivalent: "")
        editItem.target = self
        let undoItem = menu.addItem(withTitle: "退回上一次编辑（⌘Z）",
                                    action: #selector(undoEditAction), keyEquivalent: "z")
        undoItem.target = self
        undoItem.isEnabled = pin?.canUndoEdit ?? false
        menu.addItem(.separator())

        // 缩放比例：只显示，滚轮就是改它
        if let pin {
            let percent = pin.displayPercent
            let zoomInfo = menu.addItem(withTitle: "缩放 \(percent)%（滚轮缩放）", action: nil, keyEquivalent: "")
            zoomInfo.isEnabled = false
        }

        let miniItem = menu.addItem(withTitle: "显示缩略图（图比屏幕大时，悬停出现）",
                                    action: #selector(toggleMinimap), keyEquivalent: "")
        miniItem.target = self
        miniItem.state = Settings.pinMinimap ? .on : .off

        menu.addItem(.separator())
        let shadowItem = menu.addItem(withTitle: "显示阴影", action: #selector(toggleShadow), keyEquivalent: "")
        shadowItem.target = self
        shadowItem.state = pin?.showsShadow == true ? .on : .off
        if let pin {
            let other = (pin.groupIndex + 1) % PinManager.groupCount
            let n = PinManager.pinCount(inGroup: pin.groupIndex)
            let move = menu.addItem(withTitle: "移到第 \(other + 1) 组（当前第 \(pin.groupIndex + 1) 组，共 \(n) 张）",
                                    action: #selector(moveToOtherGroup), keyEquivalent: "")
            move.target = self
        }

        menu.addItem(.separator())
        menu.addItem(withTitle: "关闭这张（Esc / 双击）", action: #selector(closePin), keyEquivalent: "").target = self
        menu.addItem(withTitle: "关闭全部贴图", action: #selector(closeAllPins), keyEquivalent: "").target = self
        return menu
    }

    @objc func undoEditAction() { (window as? PinWindow)?.undoEdit() }

    @objc func editThisPin() {
        guard let pin = window as? PinWindow else { return }
        CaptureController.shared.editPin(pin)
    }

    @objc func toggleMinimap() {
        Settings.pinMinimap.toggle()
        (window as? PinWindow)?.pulseMinimap()
    }

    @objc func moveToOtherGroup() {
        guard let pin = window as? PinWindow else { return }
        let target = PinManager.moveToOtherGroup(pin)
        if target != PinManager.currentGroup {
            Toast.show("已移到第 \(target + 1) 组，按 ⌘F3 切过去看",
                       near: NSPoint(x: pin.frame.midX, y: pin.frame.minY - 40), duration: 1.8)
        }
    }

    @objc func closeAllPins() {
        for p in PinWindow.all where p.isVisible { p.close() }
    }

    override func rightMouseDown(with event: NSEvent) {
        NSMenu.popUpContextMenu(buildContextMenu(), with: event, for: self)
    }

    @objc func copyToPasteboard() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([image])
    }

    @objc func saveImage() {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "SnipSpot-pin.png"
        SaveDir.apply(to: panel, fallback: FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first)
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url)
            SaveDir.note(url)
        }
    }

    @objc func toggleShadow(_ sender: NSMenuItem) {
        guard let pin = window as? PinWindow else { return }
        pin.showsShadow.toggle()
        sender.state = pin.showsShadow ? .on : .off
        Toast.show(pin.showsShadow ? "这张贴图已打开阴影" : "这张贴图已关闭阴影",
                   near: NSPoint(x: pin.frame.midX, y: pin.frame.minY - 40), duration: 1.6)
    }

    @objc func closePin() {
        window?.close()
    }
}

enum PinManager {

    static let groupCount = 2
    static private(set) var currentGroup = 0
    static private(set) var pinsHidden = false

    @discardableResult
    static func pin(image: NSImage, at point: NSPoint, screen: NSScreen, history: URL? = nil) -> PinWindow {
        let w = PinWindow(image: image, origin: point, group: currentGroup, screen: screen)
        w.historyKey = history?.lastPathComponent
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(w.contentView)
        NSApp.activate(ignoringOtherApps: true)
        showFirstUseTipIfNeeded(for: w)
        return w
    }

    /// 第一次贴图时提示"双击关闭"
    private static func showFirstUseTipIfNeeded(for pin: PinWindow) {
        guard Settings.hintsEnabled, !Settings.shownPinDoubleClickTip else { return }
        Settings.shownPinDoubleClickTip = true
        let frame = pin.frame
        let screen = pin.screen ?? NSScreen.main
        // 提示放在贴图下方；如果下面没空间就放上方
        var y = frame.minY - 44
        if let screen, y < screen.visibleFrame.minY + 8 { y = frame.maxY + 12 }
        Toast.show("双击贴图可关闭 · 右键有更多操作",
                   near: NSPoint(x: frame.midX, y: y),
                   duration: 4.0)
    }

    /// 点「最近捕获」：按上次关闭时的位置、大小、阴影原样贴回（缩放也一起复原）
    @discardableResult
    static func pinRecent(_ url: URL) -> Bool {
        guard var img = NSImage(contentsOf: url) else { return false }
        img = ImageSize.normalized(img)
        let key = url.lastPathComponent
        let rec = PinRecords.get(key)
        let screen = NSScreen.screens.first { s in
            guard let rec else { return false }
            return s.visibleFrame.insetBy(dx: -8, dy: -8).contains(NSPoint(x: rec.x, y: rec.y))
        } ?? NSScreen.main!

        // 上次的显示尺寸（缩放过的就按缩放后的还原；老记录没有就 1:1）
        var displaySize: NSSize?
        if let rec, let rw = rec.w, let rh = rec.h, rw >= 60, rh >= 40 {
            displaySize = NSSize(width: rw, height: rh)
        }
        let shown = displaySize ?? img.size

        var origin: NSPoint
        if let rec {
            origin = NSPoint(x: rec.x, y: rec.y)
        } else {
            // 没有记录（比如很久以前截的）：放在这块屏幕正中
            let vf = screen.visibleFrame
            origin = NSPoint(x: vf.midX - img.size.width / 2, y: vf.midY - img.size.height / 2)
        }
        // 别让贴图整块跑到屏幕外
        let vf = screen.visibleFrame
        origin.x = max(vf.minX + 8, min(origin.x, vf.maxX - min(shown.width, vf.width) - 8))
        origin.y = max(vf.minY + 8, min(origin.y, vf.maxY - min(shown.height, vf.height) - 8))

        let w = PinWindow(image: img, origin: origin, group: currentGroup, screen: screen,
                          displaySize: displaySize)
        w.historyKey = key
        w.hasEdits = rec?.edited ?? false
        w.showsShadow = rec?.shadow ?? Settings.pinShadow
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(w.contentView)
        w.select()
        NSApp.activate(ignoringOtherApps: true)
        Log.write("动作：重新贴图 \(key)（原点 \(origin.x), \(origin.y) · 显示 \(Int(w.frame.width))×\(Int(w.frame.height)) · 实测 \(w.displayPercent)% · 阴影 \(w.showsShadow)）")
        return true
    }

    /// F3：把剪贴板里的图片或文字贴到屏幕上
    @discardableResult
    static func pinFromPasteboard() -> Bool {
        let pb = NSPasteboard.general
        if let img = pb.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage {
            place(img)
            return true
        }
        if let text = pb.string(forType: .string), !text.isEmpty, let img = renderText(text) {
            place(img)
            return true
        }
        let alert = NSAlert()
        alert.messageText = "剪贴板里没有可贴的内容"
        alert.informativeText = "先复制一张图或一段文字，再按贴图快捷键。"
        alert.runModal()
        return false
    }

    /// ⇧F3：隐藏 / 显示所有贴图
    @discardableResult
    static func toggleAll() -> Bool {
        pinsHidden.toggle()
        for pin in PinWindow.all {
            pin.minimapAllowed = !pinsHidden
            if pinsHidden { pin.orderOut(nil) } else { pin.orderFront(nil) }
            pin.updateMinimap()
        }
        return pinsHidden
    }

    /// 切到指定组（0/1）：本组显示、另一组隐藏
    @discardableResult
    static func switchTo(group: Int) -> Int {
        guard group >= 0, group < groupCount else { return currentGroup }
        currentGroup = group
        pinsHidden = false
        for pin in PinWindow.all {
            let mine = (pin.groupIndex == currentGroup)
            pin.minimapAllowed = mine
            if mine { pin.orderFront(nil) } else { pin.orderOut(nil) }
            pin.updateMinimap()
        }
        NotificationCenter.default.post(name: .pinGroupsChanged, object: nil)
        return currentGroup
    }

    /// ⌘F3：切换到另一贴图组
    @discardableResult
    static func switchGroup() -> Int {
        switchTo(group: (currentGroup + 1) % groupCount)
    }

    /// 把这张贴图挪到另一组；挪过去不在当前组就收起来（对应 win 0.13.8）
    @discardableResult
    static func moveToOtherGroup(_ pin: PinWindow) -> Int {
        let target = (pin.groupIndex + 1) % groupCount
        pin.groupIndex = target
        if target != currentGroup {
            pin.minimapAllowed = false
            pin.orderOut(nil)
        } else {
            pin.minimapAllowed = true
            pin.orderFront(nil)
        }
        pin.updateMinimap()
        NotificationCenter.default.post(name: .pinGroupsChanged, object: nil)
        return target
    }

    static func pinCount(inGroup group: Int) -> Int {
        PinWindow.all.filter { $0.groupIndex == group }.count
    }

    private static func place(_ image: NSImage) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main!
        let size = image.size
        var origin = NSPoint(x: mouse.x - size.width / 2, y: mouse.y - size.height / 2)
        origin.x = max(screen.visibleFrame.minX + 8,
                       min(origin.x, screen.visibleFrame.maxX - size.width - 8))
        origin.y = max(screen.visibleFrame.minY + 8,
                       min(origin.y, screen.visibleFrame.maxY - size.height - 8))
        let w = PinWindow(image: image, origin: origin, group: currentGroup)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(w.contentView)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func renderText(_ text: String) -> NSImage? {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            .foregroundColor: NSColor.textColor
        ]
        let maxW: CGFloat = 560
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let bounding = attributed.boundingRect(with: NSSize(width: maxW, height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading])
        let size = NSSize(width: ceil(bounding.width) + 32, height: ceil(bounding.height) + 28)
        let img = NSImage(size: size)
        img.lockFocus()
        NSColor.textBackgroundColor.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
        attributed.draw(with: NSRect(x: 16, y: 14, width: size.width - 32, height: size.height - 28),
                        options: [.usesLineFragmentOrigin, .usesFontLeading])
        img.unlockFocus()
        return img
    }
}
/// 贴图放大到超出屏幕时，贴在它旁边的小缩略图（只负责显示当前位置）
extension Notification.Name {
    /// 贴图组变了（换组 / 移组），菜单栏要重画各组的张数
    static let pinGroupsChanged = Notification.Name("SnipSpotPinGroupsChanged")
}

final class PinMinimapWindow: NSWindow {

    private let mview: PinMinimapView

    init(image: NSImage) {
        mview = PinMinimapView(image: image)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 110, height: 160),
                   styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        // 本机上非不透明的无边框窗口不会被合成，必须给个不透明底色
        isOpaque = true
        backgroundColor = NSColor(calibratedWhite: 0.07, alpha: 1)
        hasShadow = true
        level = .floating
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = mview
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func update(image: NSImage, pinFrame: NSRect, screen: NSScreen) {
        mview.image = image
        let pad: CGFloat = 6
        let aspect = image.size.width / max(1, image.size.height)
        var h = min(screen.visibleFrame.height * 0.34, 200)
        var w = h * aspect
        let maxW: CGFloat = 120
        if w > maxW { w = maxW; h = max(1, w / aspect) }
        let size = NSSize(width: w + pad * 2, height: h + pad * 2)
        mview.frame = NSRect(origin: .zero, size: size)

        // 当前能看到的范围（屏幕可视区与贴图的交集），换算成 0~1 的比例，y 从上往下
        let vis = pinFrame.intersection(screen.visibleFrame)
        if vis.isEmpty || pinFrame.width <= 0 || pinFrame.height <= 0 {
            mview.fraction = NSRect(x: 0, y: 0, width: 1, height: 1)
        } else {
            mview.fraction = NSRect(x: (vis.minX - pinFrame.minX) / pinFrame.width,
                                    y: (pinFrame.maxY - vis.maxY) / pinFrame.height,
                                    width: vis.width / pinFrame.width,
                                    height: vis.height / pinFrame.height)
        }

        let vf = screen.visibleFrame
        var x = pinFrame.maxX + 10
        if x + size.width > vf.maxX { x = pinFrame.minX - size.width - 10 }
        x = min(max(vf.minX + 8, x), vf.maxX - size.width - 8)
        var y = pinFrame.midY - size.height / 2
        y = min(max(vf.minY + 8, y), vf.maxY - size.height - 8)
        setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        mview.needsDisplay = true
    }
}

final class PinMinimapView: NSView {

    var image: NSImage
    /// 可见范围在整图里的比例（0~1，原点在左上）
    var fraction: NSRect = NSRect(x: 0, y: 0, width: 1, height: 1)

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.07, alpha: 1).setFill()
        bounds.fill()
        let c = bounds.insetBy(dx: 6, dy: 6)
        guard c.width > 2, c.height > 2 else { return }
        ImageDraw.upright(image, in: c)
        let r = NSRect(x: c.minX + fraction.minX * c.width,
                       y: c.minY + fraction.minY * c.height,
                       width: max(3, fraction.width * c.width),
                       height: max(3, fraction.height * c.height))
        NSColor.controlAccentColor.withAlphaComponent(0.95).setStroke()
        let p = NSBezierPath(rect: r)
        p.lineWidth = 1.5
        p.stroke()
    }
}
