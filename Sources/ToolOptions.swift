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
    private let styleSeg = NSSegmentedControl()
    private let headSeg = NSSegmentedControl()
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

        styleSeg.segmentCount = 2
        styleSeg.setLabel(LineStyle.solid.title, forSegment: 0)
        styleSeg.setLabel(LineStyle.dashed.title, forSegment: 1)
        styleSeg.segmentStyle = .rounded
        styleSeg.controlSize = .small
        styleSeg.trackingMode = .selectOne
        styleSeg.target = self
        styleSeg.action = #selector(styleChanged)
        addSubview(styleSeg)

        headSeg.segmentCount = ArrowHead.allCases.count
        for (i, h) in ArrowHead.allCases.enumerated() {
            headSeg.setLabel(h.title, forSegment: i)
            headSeg.setWidth(58, forSegment: i)
        }
        headSeg.segmentStyle = .rounded
        headSeg.controlSize = .small
        headSeg.trackingMode = .selectOne
        headSeg.target = self
        headSeg.action = #selector(headChanged)
        addSubview(headSeg)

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

        styleSeg.selectedSegment = lineStyle.rawValue
        headSeg.selectedSegment = arrowHead.rawValue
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

    @objc private func styleChanged() {
        onLineStyle?(LineStyle(rawValue: max(0, styleSeg.selectedSegment)) ?? .solid)
    }

    @objc private func headChanged() {
        onArrowHead?(ArrowHead(rawValue: max(0, headSeg.selectedSegment)) ?? .end)
    }

    @objc private func fontChanged() {
        let i = max(0, fontPopup.indexOfSelectedItem)
        let name = i < fontChoices.count ? fontChoices[i].fontName : ""
        onFont?(name, CGFloat(slider.doubleValue.rounded()))
    }
}