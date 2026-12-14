import AppKit

final class PinWindow: NSWindow, NSWindowDelegate {

    static var all: [PinWindow] = []
    /// 当前"选中"的贴图（点一下即可选中，按空格回到编辑工具栏）
    static weak var selected: PinWindow?

    private(set) var image: NSImage
    let groupIndex: Int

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

    /// 重新编辑后替换内容：保持左上角不动，尺寸跟着新画面走
    func setImage(_ img: NSImage) {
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
    }

    init(image: NSImage, origin: NSPoint, group: Int, screen: NSScreen? = nil) {
        self.image = image
        self.groupIndex = group
        var size = image.size
        if size.width < 10 || size.height < 10 { size = NSSize(width: 10, height: 10) }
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
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        let view = PinView(image: image)
        view.frame = NSRect(origin: .zero, size: size)
        contentView = view
        delegate = self
        PinWindow.all.append(self)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func windowDidResignKey(_ notification: Notification) {
        if PinWindow.selected === self {
            isSelected = false
            PinWindow.selected = nil
        }
    }

    func windowWillClose(_ notification: Notification) {
        PinWindow.all.removeAll { $0 === self }
    }
}

final class PinView: NSView {
    var image: NSImage
    var cornerRadius: CGFloat = 4

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                xRadius: cornerRadius, yRadius: cornerRadius)
        path.addClip()
        ImageDraw.upright(image, in: bounds)
        if (window as? PinWindow)?.isSelected == true {
            NSColor.controlAccentColor.withAlphaComponent(0.95).setStroke()
            let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1),
                                      xRadius: cornerRadius, yRadius: cornerRadius)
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
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            copyToPasteboard()
            return
        }
        super.keyDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let w = window else { return }
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.1 else { return }
        let factor = 1 + delta * 0.02
        var frame = w.frame
        let newW = max(40, frame.width * factor)
        let newH = max(40, frame.height * factor)
        frame.size = NSSize(width: newW, height: newH)
        w.setFrame(frame, display: true)
        w.contentView?.frame = NSRect(origin: .zero, size: frame.size)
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
        window?.performDrag(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(withTitle: "复制图片", action: #selector(copyToPasteboard), keyEquivalent: "").target = self
        menu.addItem(withTitle: "保存为 PNG…", action: #selector(saveImage), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "关闭", action: #selector(closePin), keyEquivalent: "").target = self
        NSMenu.popUpContextMenu(menu, with: event, for: self)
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
        if panel.runModal() == .OK, let url = panel.url {
            try? data.write(to: url)
        }
    }

    @objc func closePin() {
        window?.close()
    }
}

enum PinManager {

    static let groupCount = 2
    static private(set) var currentGroup = 0
    static private(set) var pinsHidden = false

    static func pin(image: NSImage, at point: NSPoint, screen: NSScreen) {
        let w = PinWindow(image: image, origin: point, group: currentGroup, screen: screen)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(w.contentView)
        NSApp.activate(ignoringOtherApps: true)
        showFirstUseTipIfNeeded(for: w)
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
            if pinsHidden { pin.orderOut(nil) } else { pin.orderFront(nil) }
        }
        return pinsHidden
    }

    /// ⌘F3：切换到另一贴图组
    @discardableResult
    static func switchGroup() -> Int {
        currentGroup = (currentGroup + 1) % groupCount
        pinsHidden = false
        for pin in PinWindow.all {
            if pin.groupIndex == currentGroup {
                pin.orderFront(nil)
            } else {
                pin.orderOut(nil)
            }
        }
        return currentGroup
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
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 8, yRadius: 8).fill()
        attributed.draw(with: NSRect(x: 16, y: 14, width: size.width - 32, height: size.height - 28),
                        options: [.usesLineFragmentOrigin, .usesFontLeading])
        img.unlockFocus()
        return img
    }
}