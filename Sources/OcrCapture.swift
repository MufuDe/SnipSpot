import AppKit
import Vision

/// 一次识别出来的东西：文字行 + 二维码/条形码
struct OCRResult {
    var lines: [String] = []
    var codes: [String] = []
    var codeKinds: [String] = []

    var text: String { lines.joined(separator: "\n") }
    var isEmpty: Bool { lines.isEmpty && codes.isEmpty }
    var summary: String {
        var parts: [String] = []
        if !lines.isEmpty { parts.append("\(lines.count) 行文字") }
        if !codes.isEmpty { parts.append("\(codes.count) 个二维码 / 条码") }
        return parts.isEmpty ? "什么都没有识别到" : parts.joined(separator: " · ")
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
    private var result = OCRResult()

    static var isShowing: Bool { current?.isVisible ?? false }

    static func show(_ result: OCRResult) {
        current?.close()
        let panel = OCRResultPanel(result: result)
        current = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    init(result: OCRResult) {
        self.result = result
        super.init(contentRect: NSRect(x: 0, y: 0, width: 470, height: 380),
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
        textView.string = bodyText(result)
        scroll.documentView = textView
        content.addSubview(scroll)

        let copyButton = NSButton(title: "复制", target: self, action: #selector(copyAll))
        copyButton.bezelStyle = .rounded
        copyButton.keyEquivalent = "\r"
        copyButton.frame = NSRect(x: w - 168, y: 14, width: 74, height: 28)
        copyButton.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(copyButton)

        let closeButton = NSButton(title: "关闭", target: self, action: #selector(closePanel))
        closeButton.bezelStyle = .rounded
        closeButton.keyEquivalent = "\u{1b}"
        closeButton.frame = NSRect(x: w - 88, y: 14, width: 74, height: 28)
        closeButton.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(closeButton)

        center()
    }

    private func bodyText(_ r: OCRResult) -> String {
        var parts: [String] = []
        if !r.lines.isEmpty { parts.append(r.text) }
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
        let text = textView.string
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        Toast.show("已复制识别结果")
    }

    @objc private func closePanel() {
        close()
    }
}