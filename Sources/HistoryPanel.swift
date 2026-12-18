import AppKit

/// 截屏历史面板：菜单里那些小缩略图太挤，这里给一整面能看能删的墙
final class HistoryPanelController: NSWindowController, NSWindowDelegate {

    /// 点条目 → 按原来的位置贴回（走 AppDelegate，和托盘菜单同一条路）
    var onPin: ((URL) -> Void)?

    enum Filter: Int { case all = 0, original = 1, edited = 2 }

    private var filter: Filter = .all
    private let seg = NSSegmentedControl(labels: ["全部", "原图", "已标注"],
                                         trackingMode: .selectOne, target: nil, action: nil)
    private let countLabel = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let stack = NSStackView()
    /// 滚动区里的容器：AppKit 的 StackView 不是 flipped，直接当 documentView 会从下往上排
    private let canvas = FlippedCanvas()
    private let orphanLabel = NSTextField(labelWithString: "")
    private var orphanButton: NSButton!

    convenience init() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 600),
                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "截屏历史"
        win.minSize = NSSize(width: 380, height: 320)
        self.init(window: win)
        win.delegate = self
        build()
        if !win.setFrameUsingName("HistoryPanel") {
            win.center()
        }
        win.setFrameAutosaveName("HistoryPanel")
        reload()
    }

    // MARK: - 界面

    private func build() {
        guard let win = window, let content = win.contentView else { return }

        let top = NSView()
        top.translatesAutoresizingMaskIntoConstraints = false

        seg.target = self
        seg.action = #selector(filterChanged)
        seg.selectedSegment = 0
        seg.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(seg)

        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(countLabel)

        let openFolder = NSButton(title: "打开文件夹", target: self,
                                  action: #selector(openFolder))
        openFolder.bezelStyle = .rounded
        openFolder.controlSize = .small
        openFolder.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(openFolder)

        content.addSubview(top)

        stack.orientation = .vertical
        stack.spacing = 2
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: canvas.topAnchor),
            stack.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: canvas.bottomAnchor)
        ])

        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = canvas
        content.addSubview(scroll)

        let bottom = NSView()
        bottom.translatesAutoresizingMaskIntoConstraints = false
        orphanLabel.font = NSFont.systemFont(ofSize: 11.5)
        orphanLabel.textColor = .secondaryLabelColor
        orphanLabel.translatesAutoresizingMaskIntoConstraints = false
        bottom.addSubview(orphanLabel)
        orphanButton = NSButton(title: "清理孤立备份", target: self, action: #selector(cleanOrphans))
        orphanButton.bezelStyle = .rounded
        orphanButton.controlSize = .small
        orphanButton.translatesAutoresizingMaskIntoConstraints = false
        bottom.addSubview(orphanButton)
        content.addSubview(bottom)

        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            top.heightAnchor.constraint(equalToConstant: 24),

            seg.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            seg.centerYAnchor.constraint(equalTo: top.centerYAnchor),
            countLabel.leadingAnchor.constraint(equalTo: seg.trailingAnchor, constant: 12),
            countLabel.centerYAnchor.constraint(equalTo: top.centerYAnchor),
            openFolder.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            openFolder.centerYAnchor.constraint(equalTo: top.centerYAnchor),

            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -8),

            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            bottom.heightAnchor.constraint(equalToConstant: 26),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),

            orphanLabel.leadingAnchor.constraint(equalTo: bottom.leadingAnchor),
            orphanLabel.centerYAnchor.constraint(equalTo: bottom.centerYAnchor),
            orphanButton.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            orphanButton.centerYAnchor.constraint(equalTo: bottom.centerYAnchor)
        ])

        canvas.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
    }

    // MARK: - 数据

    /// 当前筛选下要显示的条目
    func visibleFiles() -> [URL] {
        let all = History.files()
        switch filter {
        case .all: return all
        case .original: return all.filter { PinRecords.get($0.lastPathComponent)?.edited != true }
        case .edited: return all.filter { PinRecords.get($0.lastPathComponent)?.edited == true }
        }
    }

    func reload() {
        guard isWindowLoaded, let win = window else { return }
        _ = win
        for v in stack.arrangedSubviews {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let list = visibleFiles()
        countLabel.stringValue = "\(list.count) 条 · \(History.sizeText())"
        if list.isEmpty {
            let empty = NSTextField(labelWithString: filter == .edited
                                    ? "还没有标注过的截屏" : "这里还没有截屏")
            empty.textColor = .tertiaryLabelColor
            empty.font = NSFont.systemFont(ofSize: 12.5)
            empty.alignment = .center
            empty.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(empty)
            empty.heightAnchor.constraint(equalToConstant: 120).isActive = true
            empty.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "MM-dd HH:mm:ss"
        for url in list {
            let info = CaptureThumbnail.load(url: url)
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date()
            let sizeText = info.map { "\($0.width) × \($0.height)" } ?? "图片"
            let edited = PinRecords.get(url.lastPathComponent)?.edited == true
            let hasBackup = FileManager.default.fileExists(
                atPath: History.originalsDirectory.appendingPathComponent(url.lastPathComponent).path)
            let row = HistoryRowView(thumb: info?.image, ratio: info?.aspect,
                                     title: "\(sizeText)   \(fmt.string(from: date))",
                                     subtitle: edited
                                        ? (hasBackup ? "已标注 · 有原图备份" : "已标注")
                                        : "原图",
                                     edited: edited)
            row.onClick = { [weak self] in
                guard let self else { return }
                self.onPin?(url)
            }
            row.onRightClick = { [weak self, weak row] point in
                guard let self, let row else { return }
                self.showMenu(for: url, at: point, in: row)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
            row.heightAnchor.constraint(equalToConstant: 64).isActive = true
        }
        refreshOrphans()
    }

    private func refreshOrphans() {
        let n = History.orphanBackups().count
        orphanLabel.stringValue = n == 0 ? "没有孤立的原图备份" : "有 \(n) 份原图备份找不到对应历史"
        orphanButton.isEnabled = n > 0
    }

    // MARK: - 动作

    @objc private func filterChanged() {
        apply(filter: Filter(rawValue: seg.selectedSegment) ?? .all)
    }

    /// 切筛选并刷新（自检也走这里，保证测的就是界面走的那条路）
    func apply(filter f: Filter) {
        filter = f
        seg.selectedSegment = f.rawValue
        reload()
    }

    @objc private func openFolder() {
        NSWorkspace.shared.open(History.directory)
    }

    @objc private func cleanOrphans() {
        let n = History.orphanBackups().count
        guard n > 0 else { return }
        History.pruneOriginalsForced(existing: Set(History.files().map { $0.lastPathComponent }))
        Log.write("动作：清理孤立原图备份 \(n) 份")
        Toast.show("清掉了 \(n) 份没有对应历史的原图备份")
        reload()
    }

    private func showMenu(for url: URL, at point: NSPoint, in view: NSView) {
        let menu = NSMenu()
        let key = url.lastPathComponent
        let backup = History.originalsDirectory.appendingPathComponent(key)
        let hasBackup = FileManager.default.fileExists(atPath: backup.path)

        let pin = NSMenuItem(title: "贴回屏幕", action: #selector(menuPin(_:)), keyEquivalent: "")
        pin.target = self
        pin.representedObject = url
        menu.addItem(pin)
        if hasBackup {
            let pinOriginal = NSMenuItem(title: "贴回原图（未标注）",
                                         action: #selector(menuPinOriginal(_:)), keyEquivalent: "")
            pinOriginal.target = self
            pinOriginal.representedObject = url
            menu.addItem(pinOriginal)
            let replace = NSMenuItem(title: "用原图替换这条历史（去掉标注）",
                                     action: #selector(menuReplace(_:)), keyEquivalent: "")
            replace.target = self
            replace.representedObject = url
            menu.addItem(replace)
        }
        menu.addItem(.separator())
        let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(menuReveal(_:)),
                                keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = url
        menu.addItem(reveal)
        let del = NSMenuItem(title: "删除这条", action: #selector(menuDelete(_:)), keyEquivalent: "")
        del.target = self
        del.representedObject = url
        menu.addItem(del)
        menu.popUp(positioning: nil, at: point, in: view)
    }

    @objc private func menuPin(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        onPin?(url)
    }

    @objc private func menuReveal(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func menuDelete(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let key = url.lastPathComponent
        guard History.delete(key) else {
            Toast.show("删不掉：文件可能已经不在了")
            return
        }
        Log.write("动作：面板删除历史 \(key)")
        Toast.show("删掉了这一条")
        reload()
    }

    @objc private func menuReplace(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        guard History.promoteOriginal(at: url.lastPathComponent) else {
            Toast.show("原图覆盖失败：备份可能已不在")
            return
        }
        for pin in PinWindow.all where pin.historyKey == url.lastPathComponent {
            if let img = NSImage(contentsOf: url) {
                pin.setImage(img, remember: false, reason: "用原图替换")
                pin.hasEdits = false
                pin.saveState()
            }
        }
        reload()
        Toast.show("已用原图替换，标注没了")
    }

    /// 「贴回原图」只贴、不改历史：先落一条新历史再贴，和托盘菜单里的行为一致
    @objc private func menuPinOriginal(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let backup = History.originalsDirectory.appendingPathComponent(url.lastPathComponent)
        guard var img = NSImage(contentsOf: backup) else {
            Toast.show("这张图没有原图备份")
            return
        }
        img = ImageSize.normalized(img)
        let newURL = History.add(img)
        let rec = PinRecords.get(url.lastPathComponent)
        let screen = NSScreen.screens.first { s in
            guard let rec else { return false }
            return s.visibleFrame.insetBy(dx: -8, dy: -8).contains(NSPoint(x: rec.x, y: rec.y))
        } ?? NSScreen.main!
        let vf = screen.visibleFrame
        var origin = rec.map { NSPoint(x: $0.x, y: $0.y) }
            ?? NSPoint(x: vf.midX - img.size.width / 2, y: vf.midY - img.size.height / 2)
        origin.x = max(vf.minX + 8, min(origin.x, vf.maxX - min(img.size.width, vf.width) - 8))
        origin.y = max(vf.minY + 8, min(origin.y, vf.maxY - min(img.size.height, vf.height) - 8))
        PinManager.pin(image: img, at: origin, screen: screen, history: newURL)
        Log.write("动作：面板贴回原图 \(url.lastPathComponent)")
        reload()
    }
}

/// 从上往下排的滚动容器（AppKit 默认原点在左下，StackView 当 documentView 会倒着长）
final class FlippedCanvas: NSView {
    override var isFlipped: Bool { true }
}

/// 面板里的一行：缩略图 + 尺寸/时间 + 原图/已标注
final class HistoryRowView: NSView {

    private let thumb: NSImage?
    private let ratio: CGFloat?
    private let title: String
    private let subtitle: String
    private let edited: Bool
    private var hovered = false
    private var tracking: NSTrackingArea?
    var onClick: (() -> Void)?
    var onRightClick: ((NSPoint) -> Void)?

    init(thumb: NSImage?, ratio: CGFloat?, title: String, subtitle: String, edited: Bool) {
        self.thumb = thumb
        self.ratio = ratio
        self.title = title
        self.subtitle = subtitle
        self.edited = edited
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 64))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero,
                               options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event.locationInWindow)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onRightClick?(event.locationInWindow)
            return
        }
        let act = onClick
        DispatchQueue.main.async { act?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered {
            NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6).fill()
        }
        let box = NSRect(x: 12, y: 10, width: 76, height: 44)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
        NSColor.black.withAlphaComponent(0.14).setStroke()
        let border = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
        border.lineWidth = 1
        border.stroke()
        if let thumb {
            var w = box.width - 6
            var h = w / max(0.2, ratio ?? 1)
            if h > box.height - 6 {
                h = box.height - 6
                w = h * max(0.2, ratio ?? 1)
            }
            let r = NSRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
            thumb.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
        }

        let fg: NSColor = hovered ? .white : .labelColor
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: fg
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: hovered ? NSColor.white.withAlphaComponent(0.85) : NSColor.secondaryLabelColor
        ]
        (title as NSString).draw(at: NSPoint(x: box.maxX + 12, y: 14), withAttributes: titleAttrs)
        let sub = (edited ? "✎ " : "") + subtitle
        (sub as NSString).draw(at: NSPoint(x: box.maxX + 12, y: 36), withAttributes: subAttrs)
    }
}