import AppKit

/// 自检窗口（macOS）：跑一遍检查、把结果摆出来、可以整段复制。
/// 底部有一排「去修它」按钮，只会打开对应的系统设置面板，不改任何东西。
final class DiagnosticsWindowController: NSObject, NSWindowDelegate {

    static private var current: DiagnosticsWindowController?

    static func show() {
        if let c = current, let w = c.window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            c.runAgain()
            return
        }
        let c = DiagnosticsWindowController()
        current = c
        c.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        c.runAgain()
    }

    private var window: NSWindow?
    private let textView = NSTextView()
    private let status = NSTextField(labelWithString: "")
    private var lastItems: [Diagnostics.Item] = []
    private let fixStack = NSStackView()

    private override init() {
        super.init()
        build()
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 580),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = "SnipSpot 自检"
        w.center()
        w.delegate = self
        w.isReleasedWhenClosed = false

        let content = NSView(frame: w.contentLayoutRect)
        content.autoresizingMask = [.width, .height]
        w.contentView = content

        status.stringValue = "正在自检…"
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.frame = NSRect(x: 16, y: content.bounds.height - 30, width: 720, height: 18)
        status.autoresizingMask = [.width, .minYMargin]
        content.addSubview(status)

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 92,
                                                width: content.bounds.width - 32,
                                                height: content.bounds.height - 132))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1)
        textView.textColor = NSColor(calibratedWhite: 0.92, alpha: 1)
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        scroll.documentView = textView
        content.addSubview(scroll)

        // 「去修它」按钮行
        fixStack.orientation = .horizontal
        fixStack.spacing = 8
        fixStack.frame = NSRect(x: 16, y: 52, width: content.bounds.width - 32, height: 30)
        fixStack.autoresizingMask = [.width, .maxYMargin]
        content.addSubview(fixStack)

        // 底部按钮
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 8
        row.frame = NSRect(x: 16, y: 12, width: content.bounds.width - 32, height: 30)
        row.autoresizingMask = [.width, .maxYMargin]
        row.addArrangedSubview(button("重新自检", #selector(rerun)))
        row.addArrangedSubview(button("复制全部", #selector(copyAll)))
        row.addArrangedSubview(button("复制诊断包", #selector(copyBundle)))
        row.addArrangedSubview(button("另存为…", #selector(saveAs)))
        row.addArrangedSubview(NSView())   // 撑开，关闭靠右
        row.addArrangedSubview(button("关闭", #selector(closeWindow)))
        content.addSubview(row)

        self.window = w
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return b
    }

    // MARK: - 跑

    func runAgain() {
        status.stringValue = "正在自检…（会真截一张图、真写两帧 H.264、真跑一次 OCR，大约几秒）"
        clearFixes()
        textView.string = ""
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let items = Diagnostics.run()
            let text = Diagnostics.report(items)
            DispatchQueue.main.async {
                guard let self else { return }
                self.textView.string = text
                self.lastItems = items
                let bad = items.filter { $0.ok == false }
                self.status.stringValue = bad.isEmpty
                    ? "自检完成 · 各项正常（⌘A ⌘C 可复制）"
                    : "自检完成 · \(bad.count) 项需要注意 —— 点下面的按钮去对应的设置里改"
                self.showFixes(items)
            }
        }
    }

    private func clearFixes() {
        for v in fixStack.arrangedSubviews { v.removeFromSuperview() }
    }

    private func showFixes(_ items: [Diagnostics.Item]) {
        clearFixes()
        var seen = Set<String>()
        for it in items {
            guard it.ok == false, let fix = it.fix, !seen.contains(fix.url) else { continue }
            seen.insert(fix.url)
            let b = button(fix.title, #selector(openFix(_:)))
            b.identifier = NSUserInterfaceItemIdentifier(fix.url)
            b.toolTip = "只会打开系统设置，不会替你改任何东西"
            fixStack.addArrangedSubview(b)
        }
        if fixStack.arrangedSubviews.isEmpty {
            let l = NSTextField(labelWithString: "没有需要处理的建议动作")
            l.textColor = .secondaryLabelColor
            l.font = .systemFont(ofSize: 12)
            fixStack.addArrangedSubview(l)
        }
    }

    @objc private func openFix(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue else { return }
        if let url = URL(string: raw) { NSWorkspace.shared.open(url) }
    }

    @objc private func rerun() { runAgain() }

    @objc private func copyAll() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(textView.string, forType: .string)
        status.stringValue = "已复制（\(textView.string.count) 字）—— 直接粘给对方就行"
    }

    /// 自检正文 + 设置摘要（和 win 的诊断包口径一致）
    @objc private func copyBundle() {
        let base = textView.string.isEmpty ? Diagnostics.report(lastItems) : textView.string
        var text = base
        if text.contains("【设置】") == false {
            text += "\n【设置】（只列行为相关项，不含最近文件路径）\n"
            for l in Diagnostics.settingsSummary() { text += "  \(l)\n" }
            text += "\n===== 诊断包结束 =====\n"
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        status.stringValue = "诊断包已复制（\(text.count) 字）—— 自检结果 + 设置，一次给全"
    }

    @objc private func saveAs() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "snipspot-自检-\(fileNameStamp()).txt"
        panel.allowedContentTypes = [.plainText]
        SaveDir.apply(to: panel, fallback: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        panel.beginSheetModal(for: window ?? NSApp.keyWindow ?? NSWindow()) { resp in
            guard resp == .OK, let url = panel.url else { return }
            try? self.textView.string.write(to: url, atomically: true, encoding: .utf8)
            SaveDir.note(url)
            self.status.stringValue = "已保存：\(url.path)"
        }
    }

    private func fileNameStamp() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        return df.string(from: Date())
    }

    @objc private func closeWindow() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        DiagnosticsWindowController.current = nil
    }
}