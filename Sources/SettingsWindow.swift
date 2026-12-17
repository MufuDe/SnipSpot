import AppKit

/// 设置窗口：顶上一排图标页签，内容按页切换，底部是作者与仓库
/// （布局参考 macshot 的设置窗口，代码全自己写）
/// 让滚动内容从顶部开始排的翻转视图
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class SettingsWindowController: NSWindowController {

    static let shared = SettingsWindowController()
    static let changed = Notification.Name("SnipSpotSettingsChanged")

    private var tabStack: NSStackView!
    private var scroll: NSScrollView!
    private var content: NSStackView!
    private var tabButtons: [NSButton] = []
    private var current = 0

    private let tabs: [(key: String, title: String, symbol: String)] = [
        ("general", "通用", "gearshape"),
        ("menubar", "菜单栏", "menubar.rectangle"),
        ("about", "关于", "info.circle")
    ]

    static func show() {
        shared.showWindow(nil)
        shared.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                         styleMask: [.titled, .closable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = "SnipSpot 设置"
        w.isReleasedWhenClosed = false
        w.center()
        super.init(window: w)
        buildUI()
        selectTab(0)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 界面骨架

    private func buildUI() {
        guard let w = window, let root = w.contentView else { return }

        let top = NSView(frame: NSRect(x: 0, y: root.bounds.height - 92, width: root.bounds.width, height: 92))
        top.autoresizingMask = [.width, .minYMargin]
        root.addSubview(top)

        tabStack = NSStackView()
        tabStack.orientation = .horizontal
        tabStack.spacing = 10
        tabStack.alignment = .centerY
        tabStack.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(tabStack)
        NSLayoutConstraint.activate([
            tabStack.centerXAnchor.constraint(equalTo: top.centerXAnchor),
            tabStack.centerYAnchor.constraint(equalTo: top.centerYAnchor)
        ])

        for (i, t) in tabs.enumerated() {
            let b = NSButton(title: t.title, target: self, action: #selector(tabTapped(_:)))
            b.tag = i
            b.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: t.title)?
                .withSymbolConfiguration(.init(pointSize: 19, weight: .regular))
            b.imagePosition = .imageAbove
            b.imageScaling = .scaleProportionallyDown
            b.isBordered = false
            b.bezelStyle = .regularSquare
            b.font = .systemFont(ofSize: 11, weight: .medium)
            b.contentTintColor = .secondaryLabelColor
            b.wantsLayer = true
            b.layer?.cornerRadius = 9
            b.widthAnchor.constraint(equalToConstant: 84).isActive = true
            b.heightAnchor.constraint(equalToConstant: 64).isActive = true
            tabStack.addArrangedSubview(b)
            tabButtons.append(b)
        }

        let divider = NSBox(frame: NSRect(x: 0, y: root.bounds.height - 93, width: root.bounds.width, height: 1))
        divider.boxType = .separator
        divider.autoresizingMask = [.width, .maxYMargin]
        root.addSubview(divider)

        scroll = NSScrollView(frame: NSRect(x: 0, y: 40, width: root.bounds.width, height: root.bounds.height - 134))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        root.addSubview(scroll)

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc

        content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 16, left: 24, bottom: 16, right: 24)
        content.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(content)
        NSLayoutConstraint.activate([
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            content.topAnchor.constraint(equalTo: doc.topAnchor),
            content.bottomAnchor.constraint(equalTo: doc.bottomAnchor)
        ])

        // 底栏
        let footer = NSView(frame: NSRect(x: 0, y: 0, width: root.bounds.width, height: 40))
        footer.autoresizingMask = [.width, .maxYMargin]
        root.addSubview(footer)
        let sep2 = NSBox(frame: NSRect(x: 0, y: 39, width: root.bounds.width, height: 1))
        sep2.boxType = .separator
        sep2.autoresizingMask = [.width, .minYMargin]
        footer.addSubview(sep2)

        let author = NSTextField(labelWithString: "开发者 MufuDe")
        author.font = .systemFont(ofSize: 11)
        author.textColor = .secondaryLabelColor
        author.frame = NSRect(x: 20, y: 12, width: 240, height: 16)
        footer.addSubview(author)

        let link = NSButton(title: "github.com/MufuDe/SnipSpot", target: self, action: #selector(openRepo))
        link.isBordered = false
        link.font = .systemFont(ofSize: 11)
        link.contentTintColor = .linkColor
        link.sizeToFit()
        link.frame.origin = NSPoint(x: footer.bounds.width - link.frame.width - 20, y: 8)
        link.autoresizingMask = [.minXMargin]
        footer.addSubview(link)
    }

    // MARK: - 页签

    /// 调试用：直接切到某一页
    func debugSelectTab(_ i: Int) {
        guard tabs.indices.contains(i) else { return }
        selectTab(i)
    }

    @objc private func tabTapped(_ sender: NSButton) { selectTab(sender.tag) }

    private func selectTab(_ index: Int) {
        current = index
        for (i, b) in tabButtons.enumerated() {
            let on = i == index
            b.contentTintColor = on ? .controlAccentColor : .secondaryLabelColor
            b.layer?.backgroundColor = on ? NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
                                         : NSColor.clear.cgColor
        }
        // 先结束正在编辑的输入框，免得拆视图时 resignFirstResponder 反过来触发重排
        window?.makeFirstResponder(nil)
        let olds = content.arrangedSubviews
        for v in olds { content.removeArrangedSubview(v); v.removeFromSuperview() }
        switch tabs[index].key {
        case "general": buildGeneral()
        case "menubar": buildMenuBar()
        default: buildAbout()
        }
    }

    // MARK: - 控件小工具

    private func heading(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 13, weight: .semibold)
        l.textColor = .labelColor
        return l
    }

    private func note(_ text: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        l.maximumNumberOfLines = 0
        l.preferredMaxLayoutWidth = 560
        return l
    }

    private func check(_ title: String, on: Bool, tag: Int, action: Selector, enabled: Bool = true) -> NSButton {
        let b = NSButton(checkboxWithTitle: title, target: self, action: action)
        b.state = on ? .on : .off
        b.tag = tag
        b.isEnabled = enabled
        b.font = .systemFont(ofSize: 12)
        return b
    }

    // MARK: - 通用

    private func buildGeneral() {
        content.addArrangedSubview(heading("截屏"))
        let delayRow = NSStackView()
        delayRow.orientation = .horizontal
        delayRow.spacing = 8
        delayRow.addArrangedSubview(NSTextField(labelWithString: "延时捕获："))
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: ["无", "3 秒", "5 秒", "10 秒", "30 秒"])
        let options = [0, 3, 5, 10, 30]
        popup.selectItem(at: options.firstIndex(of: Settings.captureDelay) ?? 0)
        popup.target = self
        popup.action = #selector(delayChanged(_:))
        delayRow.addArrangedSubview(popup)
        delayRow.addArrangedSubview(note("截屏前等这么久；滚动捕获框完也按这个时间倒计时"))
        content.addArrangedSubview(delayRow)

        content.addArrangedSubview(heading("提示与外观"))
        content.addArrangedSubview(check("显示屏幕提示（气泡 / 首次使用说明）", on: Settings.hintsEnabled,
                                        tag: 0, action: #selector(toggleHints)))
        content.addArrangedSubview(check("贴图默认带阴影（单张可在右键里单独关）", on: Settings.pinShadow,
                                        tag: 0, action: #selector(togglePinShadow)))
        content.addArrangedSubview(check("贴图缩略图（图比屏幕大时，鼠标移上去才出现）", on: Settings.pinMinimap,
                                        tag: 0, action: #selector(togglePinMinimap)))
        content.addArrangedSubview(check("保存对话框记住上次的位置（关掉则每次从默认目录开始）",
                                        on: Settings.rememberSaveDir, tag: 0,
                                        action: #selector(toggleRememberSaveDir)))
        content.addArrangedSubview(check("原图备份永久保留（不跟历史裁剪一起清）", on: Settings.keepOriginals,
                                        tag: 0, action: #selector(toggleKeepOriginals)))
        content.addArrangedSubview(note("标注前的原图存在 history/原始/，默认跟历史条数一起裁剪"))

        let countRow = NSStackView()
        countRow.orientation = .horizontal
        countRow.spacing = 8
        countRow.addArrangedSubview(NSTextField(labelWithString: "最近捕获显示条数："))
        let field = NSTextField(string: "\(Settings.recentCount)")
        field.alignment = .center
        field.widthAnchor.constraint(equalToConstant: 60).isActive = true
        field.target = self
        field.action = #selector(recentCountChanged(_:))
        countRow.addArrangedSubview(field)
        countRow.addArrangedSubview(note("1–100，默认 10"))
        content.addArrangedSubview(countRow)

        content.addArrangedSubview(heading("快捷键"))
        content.addArrangedSubview(note("全局快捷键固定为：F1 截屏 / ⌘F1 截屏并自动复制 / ⇧F1 自定义截屏 / ⇧⌘T OCR / ⇧⌘P 四点透视 / ⌥F1 上次区域 / F3 贴图 / ⇧F3 隐藏贴图 / ⌘F3 换贴图组 / ⇧⌘R 录制区域。\n想临时全停用，用菜单里的「禁用快捷键」。"))
    }

    @objc private func delayChanged(_ sender: NSPopUpButton) {
        let options = [0, 3, 5, 10, 30]
        Settings.captureDelay = options[max(0, sender.indexOfSelectedItem)]
        notify()
    }

    @objc private func toggleHints() {
        Settings.hintsEnabled.toggle()
        notify()
        selectTab(current)
    }

    @objc private func toggleKeepOriginals() {
        Settings.keepOriginals.toggle()
        notify()
        selectTab(current)
    }

    @objc private func toggleRememberSaveDir() {
        Settings.rememberSaveDir.toggle()
        notify()
        selectTab(current)
    }

    @objc private func togglePinMinimap() {
        Settings.pinMinimap.toggle()
        for pin in PinWindow.all {
            if Settings.pinMinimap { pin.updateMinimap() } else { pin.updateMinimap() }
        }
        notify()
        selectTab(current)
    }

    @objc private func togglePinShadow() {
        Settings.pinShadow.toggle()
        PinWindow.applyShadowToAll(Settings.pinShadow)
        notify()
        selectTab(current)
    }

    @objc private func recentCountChanged(_ sender: NSTextField) {
        Settings.recentCount = Int(sender.stringValue) ?? 10
        sender.stringValue = "\(Settings.recentCount)"
        notify()
    }

    // MARK: - 菜单栏

    private func buildMenuBar() {
        content.addArrangedSubview(heading("菜单栏显示哪些项"))
        content.addArrangedSubview(note("带快捷键的项常驻菜单、不能关（不然看着像功能没了）。没快捷键的项可以整组开关，也可以只留其中几项。改完菜单立刻生效。"))

        for section in MenuCatalog.sections {
            content.addArrangedSubview(spacer(6))
            let header = NSStackView()
            header.orientation = .horizontal
            header.spacing = 8
            if section.hasConfigurable {
                let master = check("\(section.title)（整组开关）", on: Settings.isSectionVisible(section.key),
                                   tag: 0, action: #selector(sectionToggled(_:)))
                master.tag = MenuCatalog.sections.firstIndex { $0.key == section.key } ?? 0
                master.font = .systemFont(ofSize: 12, weight: .semibold)
                header.addArrangedSubview(master)
                header.addArrangedSubview(note(section.note))
            } else {
                let l = NSTextField(labelWithString: "\(section.title)")
                l.font = .systemFont(ofSize: 12, weight: .semibold)
                l.textColor = .secondaryLabelColor
                header.addArrangedSubview(l)
                header.addArrangedSubview(note("全部带快捷键，常驻菜单"))
            }
            content.addArrangedSubview(header)

            for item in section.items {
                let row = NSStackView()
                row.orientation = .horizontal
                row.spacing = 6
                row.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 0)
                if let sc = item.shortcut {
                    let l = NSTextField(labelWithString: "\(item.title)   ·   \(sc)")
                    l.font = .systemFont(ofSize: 12)
                    l.textColor = .tertiaryLabelColor
                    row.addArrangedSubview(l)
                    let tagLabel = NSTextField(labelWithString: "常驻")
                    tagLabel.font = .systemFont(ofSize: 10)
                    tagLabel.textColor = .tertiaryLabelColor
                    row.addArrangedSubview(tagLabel)
                } else {
                    let b = check(item.title, on: Settings.isMenuVisible(item.id), tag: 0,
                                  action: #selector(itemToggled(_:)))
                    b.identifier = NSUserInterfaceItemIdentifier(item.id)
                    row.addArrangedSubview(b)
                }
                content.addArrangedSubview(row)
            }
        }

        content.addArrangedSubview(spacer(8))
        let reset = NSButton(title: "全部显示", target: self, action: #selector(showAllItems))
        content.addArrangedSubview(reset)
    }

    private func spacer(_ h: CGFloat) -> NSView {
        let v = NSView()
        v.heightAnchor.constraint(equalToConstant: h).isActive = true
        return v
    }

    @objc private func sectionToggled(_ sender: NSButton) {
        let idx = sender.tag
        guard MenuCatalog.sections.indices.contains(idx) else { return }
        let section = MenuCatalog.sections[idx]
        Settings.setSectionVisible(section.key, sender.state == .on)
        notify()
        selectTab(current)
    }

    @objc private func itemToggled(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        Settings.setMenuVisible(id, sender.state == .on)
        notify()
        selectTab(current)
    }

    @objc private func showAllItems() {
        Settings.hiddenMenuItems = []
        notify()
        selectTab(current)
    }

    // MARK: - 关于

    private func buildAbout() {
        let head = NSStackView()
        head.orientation = .horizontal
        head.spacing = 14
        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.widthAnchor.constraint(equalToConstant: 64).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 64).isActive = true
        head.addArrangedSubview(icon)

        let info = NSStackView()
        info.orientation = .vertical
        info.alignment = .leading
        info.spacing = 2
        let name = NSTextField(labelWithString: "SnipSpot")
        name.font = .systemFont(ofSize: 20, weight: .semibold)
        info.addArrangedSubview(name)
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        info.addArrangedSubview(NSTextField(labelWithString: "版本 \(ver)（build \(build)）"))
        info.addArrangedSubview(NSTextField(labelWithString: "macOS 原生截图 / 贴图 / 滚动捕获 / 录制 / 四点透视校正"))
        head.addArrangedSubview(info)
        content.addArrangedSubview(head)

        content.addArrangedSubview(spacer(10))
        content.addArrangedSubview(heading("作者"))
        let authorRow = NSStackView()
        authorRow.orientation = .horizontal
        authorRow.spacing = 8
        authorRow.addArrangedSubview(NSTextField(labelWithString: "MufuDe"))
        let link = NSButton(title: "github.com/MufuDe/SnipSpot", target: self, action: #selector(openRepo))
        link.isBordered = false
        link.contentTintColor = .linkColor
        authorRow.addArrangedSubview(link)
        content.addArrangedSubview(authorRow)

        content.addArrangedSubview(spacer(10))
        content.addArrangedSubview(heading("致谢"))
        content.addArrangedSubview(note("""
        功能取舍和交互是作者自己定的，下面两个项目只在「想要什么样的手感」层面给了参考：

        · sniplite（MrTangLuyao，Windows）——F1 截屏 / F3 贴图、选区出来就带工具栏这套操作习惯的来源。
        · macshot（sw33tLie，macOS，GPL-3.0）——同为原生 AppKit 截图工具，滚动捕获、录制编辑器、菜单分区与设置窗口的信息架构参考。

        SnipSpot 没有任何一行代码来自上面两个项目，全部用 Swift 自己写。
        """))
    }

    @objc private func openRepo() {
        if let url = URL(string: "https://github.com/MufuDe/SnipSpot") {
            NSWorkspace.shared.open(url)
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: SettingsWindowController.changed, object: nil)
    }
}