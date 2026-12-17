import AppKit
import Vision

/// 一次识别出来的东西：文字行 + 二维码/条形码
struct OCRResult {
    var lines: [String] = []
    var codes: [String] = []
    var codeKinds: [String] = []

    var text: String { lines.joined(separator: "\n") }
    /// 按偏好输出：保留换行，或把同一段里的行接成一行
    var textWithPreferredBreaks: String {
        OCRText.join(lines, keepLineBreaks: Settings.ocrKeepLineBreaks)
    }
    var isEmpty: Bool { lines.isEmpty && codes.isEmpty }
    var summary: String {
        var parts: [String] = []
        if !lines.isEmpty { parts.append("\(lines.count) 行文字") }
        if !codes.isEmpty { parts.append("\(codes.count) 个二维码 / 条码") }
        return parts.isEmpty ? "什么都没有识别到" : parts.joined(separator: " · ")
    }
}

/// 文本拼装：OCR 出来是「一行一条」，粘到别处常常希望是整段
enum OCRText {
    /// 西文字母 / 数字（决定要不要补空格）
    @inline(__always) private static func isLatinAlnum(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber)
    }

    /// 句末标点：行尾是这些就认为一句话说完了，合并时断成新段落
    private static let sentenceEnd: Set<Character> = ["。", "！", "？", "!", "?", "…", ".", "．"]

    /// 跟在句末标点后、仍然属于这一句的收尾符号
    private static let trailingChars: Set<Character> = ["」", "』", "”", "’", "）", ")", "】", "》", "〉"]

    /// 行首是列表标记（- • · 1. 1、 (1) ①…）：这种行本来就应该各占一行
    private static func startsListItem(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        if "-•·*●○▪".contains(first) { return true }
        // ①②③…（U+2460 起 20 个带圈数字）
        if first.unicodeScalars.first.map({ $0.value >= 0x2460 && $0.value <= 0x2473 }) ?? false {
            return true
        }
        // 数字开头的编号：1. / 1、 / 1) / (1) / （1）
        var rest = Substring(line)
        if first == "(" || first == "（" { rest = rest.dropFirst() }
        var digits = ""
        while let c = rest.first, c.isNumber { digits.append(c); rest = rest.dropFirst() }
        guard !digits.isEmpty, digits.count <= 3 else { return false }
        guard let sep = rest.first else { return false }
        return ".、)）．".contains(sep)
    }

    /// 这段文字是不是刚说完一句（跳过 ” 」 ） 之类的收尾符号看最后一个实字）
    private static func endsSentence(_ text: String) -> Bool {
        let chars = Array(text)
        var i = chars.count - 1
        while i >= 0 {
            let c = chars[i]
            if trailingChars.contains(c) || c == " " { i -= 1; continue }
            return sentenceEnd.contains(c)
        }
        return false
    }

    /// 宽字符（中日韩），用来判断是不是中英交界
    @inline(__always) private static func isWide(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { $0.value > 0x2E80 }
    }

    /// keep = true 原样按行；false 时把连着的行接起来：
    /// 中文与中文直接拼、两侧都是 ASCII 时补一个空格、空行留作段落分隔
    static func join(_ lines: [String], keepLineBreaks: Bool) -> String {
        if keepLineBreaks { return lines.joined(separator: "\n") }

        var out = ""
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if !out.isEmpty, !out.hasSuffix("\n") { out += "\n" }
                continue
            }
            if out.isEmpty || out.hasSuffix("\n") {
                out += line
                continue
            }
            // 上一行已经把话说完（句末标点收尾），或者这一行本身是列表项：都断行
            if endsSentence(out) || startsListItem(line) {
                out += "\n" + line
                continue
            }
            if let a = out.last, let b = line.first {
                let aLatin = isLatinAlnum(a), bLatin = isLatinAlnum(b)
                // 西文接西文要空格；中英交界也补一个（「是一个 macOS」），中文接中文直接拼
                if (aLatin && bLatin) || (aLatin && isWide(b)) || (isWide(a) && bLatin) { out += " " }
            }
            out += line
        }
        while out.contains("\n\n\n") { out = out.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return out
    }
}

enum OCRService {
    /// 同步识别（调用方自己丢到后台线程）。全本地，不联网。
    static func recognize(_ cg: CGImage) -> OCRResult {
        var out = OCRResult()

        let textReq = VNRecognizeTextRequest()
        textReq.recognitionLevel = .accurate
        textReq.usesLanguageCorrection = true
        textReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let codeReq = VNDetectBarcodesRequest()

        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform([textReq, codeReq])

        if let obs = textReq.results {
            out.lines = ordered(obs)
        }

        if let bars = codeReq.results {
            for b in bars {
                guard let payload = b.payloadStringValue, !payload.isEmpty else { continue }
                guard !out.codes.contains(payload) else { continue }
                out.codes.append(payload)
                let kind = b.symbology.rawValue
                    .replacingOccurrences(of: "VNBarcodeSymbology", with: "")
                out.codeKinds.append(kind)
            }
        }
        return out
    }

    /// 排版还原：先按横向空隙把结果分成几栏，栏内再按“从上到下、从左到右”排。
    /// 单栏的时候就跟普通排序一样；选到聊天记录那种左右两栏的区域时才不会串行。
    private static func ordered(_ obs: [VNRecognizedTextObservation]) -> [String] {
        let boxes = obs.map { $0.boundingBox }
        let centers = boxes.map { $0.midX }.sorted()
        var splits: [CGFloat] = []
        if centers.count > 1 {
            for i in 1..<centers.count where centers[i] - centers[i - 1] > 0.25 {
                splits.append((centers[i] + centers[i - 1]) / 2)
            }
        }
        func column(_ x: CGFloat) -> Int {
            splits.filter { x > $0 }.count
        }
        let indexed = obs.enumerated().sorted { a, b in
            let ca = column(a.element.boundingBox.midX)
            let cb = column(b.element.boundingBox.midX)
            if ca != cb { return ca < cb }
            // Vision 的 boundingBox 原点在左下，换成从上往下
            let ay = 1 - a.element.boundingBox.midY
            let by = 1 - b.element.boundingBox.midY
            if abs(ay - by) > 0.012 { return ay < by }
            return a.element.boundingBox.minX < b.element.boundingBox.minX
        }
        return indexed.compactMap { $0.element.topCandidates(1).first?.string }
    }
}

/// 识别结果面板：能改、能选、能复制
final class OCRResultPanel: NSPanel {
    private static var current: OCRResultPanel?
    private let textView = NSTextView()
    private let keepBox = NSButton(checkboxWithTitle: "保留换行", target: nil, action: nil)
    private let autoCopyBox = NSButton(checkboxWithTitle: "自动复制", target: nil, action: nil)
    private var result = OCRResult()

    static var isShowing: Bool { current?.isVisible ?? false }

    static func show(_ result: OCRResult) {
        current?.close()
        let panel = OCRResultPanel(result: result)
        current = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // 自动复制放在面板这一侧，勾掉之后当场就不再覆盖剪贴板
        if Settings.ocrAutoCopy { panel.copyToPasteboard(quiet: true) }
    }

    init(result: OCRResult) {
        self.result = result
        super.init(contentRect: NSRect(x: 0, y: 0, width: 520, height: 380),
                   styleMask: [.titled, .closable, .resizable],
                   backing: .buffered, defer: false)
        title = "捕获 OCR & QR"
        isReleasedWhenClosed = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        guard let content = contentView else { return }
        let w = content.bounds.width
        let h = content.bounds.height

        let head = NSTextField(labelWithString: result.summary)
        head.font = .systemFont(ofSize: 12, weight: .medium)
        head.textColor = .secondaryLabelColor
        head.frame = NSRect(x: 16, y: h - 28, width: w - 32, height: 18)
        head.autoresizingMask = [.width, .minYMargin]
        content.addSubview(head)

        let scroll = NSScrollView(frame: NSRect(x: 12, y: 52, width: w - 24, height: h - 88))
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        scroll.borderType = .bezelBorder
        let inner = scroll.contentSize
        textView.frame = NSRect(origin: .zero, size: inner)
        textView.minSize = NSSize(width: 0, height: inner.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.isEditable = true
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.string = bodyText(result, keepBreaks: Settings.ocrKeepLineBreaks)
        scroll.documentView = textView
        content.addSubview(scroll)

        keepBox.state = Settings.ocrKeepLineBreaks ? .on : .off
        keepBox.font = .systemFont(ofSize: 12)
        keepBox.target = self
        keepBox.action = #selector(toggleBreaks)
        keepBox.toolTip = "按 OCR 原来的行断开；不勾就按行接成段落"
        keepBox.frame = NSRect(x: 14, y: 18, width: 108, height: 20)
        keepBox.autoresizingMask = [.maxYMargin]
        content.addSubview(keepBox)

        autoCopyBox.state = Settings.ocrAutoCopy ? .on : .off
        autoCopyBox.font = .systemFont(ofSize: 12)
        autoCopyBox.target = self
        autoCopyBox.action = #selector(toggleAutoCopy)
        autoCopyBox.toolTip = "识别完直接把文字放进剪贴板"
        autoCopyBox.frame = NSRect(x: 126, y: 18, width: 104, height: 20)
        autoCopyBox.autoresizingMask = [.maxYMargin]
        content.addSubview(autoCopyBox)

        let copyButton = NSButton(title: "复制", target: self, action: #selector(copyAll))
        copyButton.bezelStyle = .rounded
        copyButton.keyEquivalent = "\r"
        copyButton.frame = NSRect(x: w - 168, y: 14, width: 74, height: 28)
        copyButton.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(copyButton)

        // 错框了不用关掉重来：收掉面板直接回到框选
        let retryButton = NSButton(title: "重选区域", target: self, action: #selector(retryRegion))
        retryButton.bezelStyle = .rounded
        retryButton.frame = NSRect(x: w - 262, y: 14, width: 86, height: 28)
        retryButton.autoresizingMask = [.minXMargin, .maxYMargin]
        retryButton.toolTip = "把这块重新框一次（面板会收起）"
        content.addSubview(retryButton)

        let closeButton = NSButton(title: "关闭", target: self, action: #selector(closePanel))
        closeButton.bezelStyle = .rounded
        closeButton.keyEquivalent = "\u{1b}"
        closeButton.frame = NSRect(x: w - 88, y: 14, width: 74, height: 28)
        closeButton.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(closeButton)

        // 位置和大小按窗口名记住：连着识别几段时，面板别每次都跳回正中挡内容
        let restored = setFrameUsingName(Self.frameName)
        setFrameAutosaveName(Self.frameName)
        if !restored { center() }
    }

    /// 记住 frame 用的名字（UserDefaults 键为 "NSWindow Frame OCRResultPanel"）
    private static let frameName = "OCRResultPanel"

    /// 重新框选：收掉面板，直接回到 OCR 框选状态（不再走延时）
    @objc private func retryRegion() {
        OCRResultPanel.current = nil
        close()
        DispatchQueue.main.async { CaptureController.shared.start(mode: .ocr, ignoringDelay: true) }
    }

    @objc private func toggleAutoCopy() {
        Settings.ocrAutoCopy = autoCopyBox.state == .on
    }

    /// 真正的复制动作：按钮和「自动复制」共用
    func copyToPasteboard(quiet: Bool) {
        let text = textView.string
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        if !quiet { Toast.show("已复制识别结果") }
    }

    /// 勾选框换了就只重排文字，不重新识别
    @objc private func toggleBreaks() {
        let keep = keepBox.state == .on
        Settings.ocrKeepLineBreaks = keep
        textView.string = bodyText(result, keepBreaks: keep)
    }

    private func bodyText(_ r: OCRResult, keepBreaks: Bool) -> String {
        var parts: [String] = []
        if !r.lines.isEmpty { parts.append(OCRText.join(r.lines, keepLineBreaks: keepBreaks)) }
        if !r.codes.isEmpty {
            for (i, code) in r.codes.enumerated() {
                let kind = i < r.codeKinds.count ? r.codeKinds[i] : "条码"
                parts.append("[\(kind)] \(code)")
            }
            if r.lines.isEmpty { parts.insert("（这块里没有文字，只识别到码）", at: 0) }
        }
        if parts.isEmpty { parts.append("这块里没有识别到文字或二维码。") }
        return parts.joined(separator: "\n\n")
    }

    @objc private func copyAll() {
        copyToPasteboard(quiet: false)
    }

    /// 自检入口：走一遍「重选区域」
    func testRetry() { retryRegion() }

    @objc private func closePanel() {
        close()
    }
}