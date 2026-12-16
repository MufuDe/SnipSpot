import AppKit

/// 标注工具的参数条：粗细（马赛克是颗粒）、实线 / 虚线、箭头方向、字体与字号。
/// 挂在工具栏下方，跟着当前工具显示对应的控件，改的时候只影响"当前这一笔"或"下一笔"。
final class ToolOptionsBar: NSView {

    /// 粗细 / 颗粒 / 字号变化
    var onWidth: ((CGFloat) -> Void)?
    /// 实线 / 虚线
    var onLineStyle: ((LineStyle) -> Void)?
    /// 箭头方向
    var onArrowHead: ((ArrowHead) -> Void)?
    /// 字体名（空串 = 系统字体）与字号
    var onFont: ((String, CGFloat) -> Void)?

    private let nameLabel = NSTextField(labelWithString: "粗细")
    private let slider = NSSlider()
    private let valueLabel = NSTextField(labelWithString: "")
    private let styleSeg = SegBar(items: [LineStyle.solid.title, LineStyle.dashed.title])
    private let headSeg = SegBar(items: ArrowHead.allCases.map { $0.title })
    private let fontPopup = NSPopUpButton()

    private var fontChoices: [(name: String, fontName: String)] = []

    static let height: CGFloat = 38

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = false

        nameLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        nameLabel.textColor = NSColor.white.withAlphaComponent(0.6)
        nameLabel.alignment = .left
        addSubview(nameLabel)

        slider.controlSize = .small
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged)
        addSubview(slider)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        valueLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        valueLabel.alignment = .right
        addSubview(valueLabel)

        styleSeg.onSelect = { [weak self] i in
            self?.onLineStyle?(LineStyle(rawValue: i) ?? .solid)
        }
        addSubview(styleSeg)

        headSeg.onSelect = { [weak self] i in
            self?.onArrowHead?(ArrowHead(rawValue: i) ?? .end)
        }
        addSubview(headSeg)

        fontPopup.appearance = NSAppearance(named: .darkAqua)
        fontPopup.contentTintColor = NSColor.white
        fontPopup.controlSize = .small
        fontPopup.font = .systemFont(ofSize: 11.5)
        fontPopup.target = self
        fontPopup.action = #selector(fontChanged)
        fontChoices = Self.availableFonts()
        for c in fontChoices { fontPopup.addItem(withTitle: c.name) }
        addSubview(fontPopup)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 字体清单

    private static func availableFonts() -> [(String, String)] {
        let candidates: [(String, String)] = [
            ("系统", ""),
            ("苹方", "PingFangSC-Semibold"),
            ("黑体", "STHeitiSC-Medium"),
            ("宋体", "SongtiSC-Bold"),
            ("楷体", "KaitiSC-Bold"),
            ("圆体", "YuantiSC-Bold"),
            ("等宽", "Menlo-Bold")
        ]
        return candidates.filter { $0.1.isEmpty || NSFont(name: $0.1, size: 14) != nil }
    }

    /// 配置当前要显示哪些控件。粗细的含义随工具变：矩形/椭圆/箭头/画笔=线宽，马赛克=颗粒，文字=字号。
    func configure(tool: Tool, width: CGFloat, lineStyle: LineStyle,
                   arrowHead: ArrowHead, fontName: String, fontSize: CGFloat) {
        let showWidth = tool != .text
        let showStyle = tool == .rect || tool == .ellipse || tool == .arrow
            || tool == .pen || tool == .highlight
        let showHead = tool == .arrow
        let showFont = tool == .text

        switch tool {
        case .mosaic: nameLabel.stringValue = "颗粒"
        case .text: nameLabel.stringValue = "字号"
        default: nameLabel.stringValue = "粗细"
        }

        switch tool {
        case .mosaic:
            slider.minValue = 4
            slider.maxValue = 48
        case .text:
            slider.minValue = 10
            slider.maxValue = 72
        case .highlight:
            slider.minValue = 4
            slider.maxValue = 60
        default:
            slider.minValue = 1
            slider.maxValue = 20
        }
        slider.doubleValue = Double(tool == .text ? fontSize : width)
        valueLabel.stringValue = String(format: "%.0f", slider.doubleValue)

        nameLabel.isHidden = !(showWidth || showFont)
        slider.isHidden = !(showWidth || showFont)
        valueLabel.isHidden = !(showWidth || showFont)
        styleSeg.isHidden = !showStyle
        headSeg.isHidden = !showHead
        fontPopup.isHidden = !showFont

        styleSeg.selectedIndex = lineStyle.rawValue
        headSeg.selectedIndex = arrowHead.rawValue
        if let idx = fontChoices.firstIndex(where: { $0.fontName == fontName }) {
            fontPopup.selectItem(at: idx)
        } else {
            fontPopup.selectItem(at: 0)
        }
        relayout()
    }

    private func relayout() {
        var x: CGFloat = 12
        let mid: CGFloat = bounds.height / 2

        if !nameLabel.isHidden {
            nameLabel.frame = NSRect(x: x, y: mid - 9, width: 28, height: 18)
            x += 30
            slider.frame = NSRect(x: x, y: mid - 9, width: 112, height: 18)
            x += 116
            valueLabel.frame = NSRect(x: x, y: mid - 9, width: 26, height: 18)
            x += 34
        }
        if !fontPopup.isHidden {
            fontPopup.frame = NSRect(x: x, y: mid - 11, width: 96, height: 22)
            x += 104
        }
        if !styleSeg.isHidden {
            styleSeg.frame = NSRect(x: x, y: mid - 11, width: 92, height: 22)
            x += 100
        }
        if !headSeg.isHidden {
            headSeg.frame = NSRect(x: x, y: mid - 11, width: 236, height: 22)
            x += 244
        }
        let w = max(x + 4, 80)
        frame = NSRect(x: frame.minX, y: frame.minY, width: w, height: ToolOptionsBar.height)
    }

    /// 参数条自己需要的宽度（给外面摆位置用）
    var desiredWidth: CGFloat {
        relayout()
        return frame.width
    }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        NSColor(srgbRed: 0.13, green: 0.14, blue: 0.16, alpha: 0.95).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.12).setStroke()
        bg.lineWidth = 1
        bg.stroke()
    }

    /// 别让点击漏到下面的覆盖层（否则一拖就在画框）
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

    // MARK: - 动作

    @objc private func sliderChanged() {
        let v = CGFloat(slider.doubleValue.rounded())
        slider.doubleValue = Double(v)
        valueLabel.stringValue = String(format: "%.0f", v)
        onWidth?(v)
    }

    @objc private func fontChanged() {
        let i = max(0, fontPopup.indexOfSelectedItem)
        let name = i < fontChoices.count ? fontChoices[i].fontName : ""
        onFont?(name, CGFloat(slider.doubleValue.rounded()))
    }
}

/// 参数条里的分段按钮（实线/虚线、箭头方向）。
/// 不用 NSSegmentedControl：系统样式在深色参数条上对比度太低，未选中项几乎看不清。
final class SegBar: NSView {

    var items: [String] { didSet { needsDisplay = true } }

    var selectedIndex: Int = 0 { didSet { needsDisplay = true } }

    var onSelect: ((Int) -> Void)?

    init(items: [String]) {
        self.items = items
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var segWidth: CGFloat { bounds.width / CGFloat(max(1, items.count)) }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let i = max(0, min(items.count - 1, Int(p.x / max(1, segWidth))))
        if i != selectedIndex { selectedIndex = i }
        onSelect?(i)
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let bg = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
        NSColor.white.withAlphaComponent(0.18).setFill()
        bg.fill()
        NSColor.white.withAlphaComponent(0.28).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        let n = max(1, items.count)
        let w = bounds.width / CGFloat(n)
        for (i, title) in items.enumerated() {
            let seg = NSRect(x: CGFloat(i) * w + 1, y: 1, width: w - 2, height: bounds.height - 2)
            if i == selectedIndex {
                let on = NSBezierPath(roundedRect: seg, xRadius: 5, yRadius: 5)
                NSColor(srgbRed: 0.04, green: 0.52, blue: 1, alpha: 1).setFill()
                on.fill()
            } else if i > 0 && i - 1 != selectedIndex {
                let line = NSBezierPath()
                line.move(to: NSPoint(x: seg.minX, y: seg.minY + 4))
                line.line(to: NSPoint(x: seg.minX, y: seg.maxY - 4))
                NSColor.black.withAlphaComponent(0.35).setStroke()
                line.lineWidth = 1
                line.stroke()
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: i == selectedIndex ? .semibold : .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(i == selectedIndex ? 1 : 0.95)
            ]
            let s = NSString(string: title)
            let size = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: seg.midX - size.width / 2, y: seg.midY - size.height / 2),
                   withAttributes: attrs)
        }
    }
}
