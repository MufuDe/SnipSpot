import AppKit
import AVFoundation
import AVKit
import UniformTypeIdentifiers

/// 录完之后的视频编辑器：预览、拖时间轴掐头去尾、导出 MP4 / GIF。
final class VideoEditor: NSObject, NSWindowDelegate {

    private static var all: [VideoEditor] = []
    static var debugFirst: VideoEditor? { all.first }

    static func open(_ url: URL) {
        let ed = VideoEditor(url: url)
        all.append(ed)
        ed.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private let url: URL
    private let asset: AVURLAsset
    private let player: AVPlayer
    private let window: NSWindow

    private let previewView = PreviewLayerView()
    private let timeline = TimelineView(frame: .zero)
    private let timeLabel = NSTextField(labelWithString: "0:00.0 / 0:00.0")
    private let infoLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "拖两端紫块掐头去尾 · 空格播放")
    private let playButton = NSButton(title: "播放", target: nil, action: nil)
    private let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var timeObserver: Any?

    // 图层
    private var layers: [VLayer] = []
    private var selectedLayer: Int?
    private let layerOverlay = LayerOverlayView()
    private let layerTrack = LayerTrackView(frame: .zero)
    private let layerTitle = NSTextField(labelWithString: "图层：未选中")
    private let layerValue = NSTextField(labelWithString: "")
    private let layerSlider = NSSlider(value: 1.8, minValue: 1.2, maxValue: 4, target: nil, action: nil)
    private let layerText = NSTextField(string: "文字")
    private var layerAddButtons: [NSButton] = []
    private let layerAddRow = NSView(frame: .zero)
    private let deleteButton = NSButton(title: "删除该图层", target: nil, action: nil)
    private let copyVideoButton = NSButton(title: "拷贝视频", target: nil, action: nil)
    private var videoSize = CGSize(width: 16, height: 9)

    // 画面标注
    private let drawBar = NSView()                       // 深色参数条（配色同截图编辑）
    private let shapeBar = SegBar(items: ["指针"] + VShape.allCases.map { $0.title })
    private let styleBar = SegBar(items: ["实线", "虚线"])
    private let headBar = SegBar(items: ["右", "左", "双", "无"])
    private let colorWell = NSColorWell(frame: .zero)
    private let drawTip = NSTextField(labelWithString: "选形状后在预览上拖一下，就画出一条标注")
    private var pendingShape: VShape?
    private var pendingColor = NSColor(srgbRed: 1.0, green: 0.23, blue: 0.19, alpha: 1)
    private var pendingWidthPx: CGFloat = 9
    private var pendingDashed = false
    private var pendingHead = 0
    private var barTopAnchor: CGFloat = 0
    private var draftLayer: VLayer?
    private var moveFrom: CGPoint?
    private var moveOrigin: (CGPoint, CGPoint)?

    private var duration: Double = 0
    private var trimStart: Double = 0
    private var trimEnd: Double = 0

    init(url: URL) {
        self.url = url
        asset = AVURLAsset(url: url)
        player = AVPlayer(url: url)
        window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()

        window.title = "SnipSpot 视频编辑器 — \(url.lastPathComponent)"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.minSize = NSSize(width: 820, height: 560)
        let content = EditorContent(frame: NSRect(x: 0, y: 0, width: 980, height: 660))
        window.contentView = content
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        // 预览
        previewView.player = player
        previewView.onClick = { [weak self] in self?.togglePlay() }
        previewView.wantsLayer = true
        previewView.layer?.backgroundColor = NSColor.black.cgColor
        content.addSubview(previewView)
        layerOverlay.layers = []
        previewView.addSubview(layerOverlay)

        // 控制条
        playButton.bezelStyle = .rounded
        playButton.target = self
        playButton.action = #selector(togglePlay)
        playButton.frame = NSRect(x: 0, y: 0, width: 76, height: 28)
        content.addSubview(playButton)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        timeLabel.textColor = .secondaryLabelColor
        content.addSubview(timeLabel)

        timeline.onSeek = { [weak self] t in
            self?.player.seek(to: CMTime(seconds: t, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
        }
        timeline.onTrim = { [weak self] a, b in
            self?.trimStart = a
            self?.trimEnd = b
            self?.refreshTimeLabel()
        }
        content.addSubview(timeline)

        infoLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.isEditable = false
        infoLabel.isBordered = false
        content.addSubview(infoLabel)

        hintLabel.font = .systemFont(ofSize: 11.5)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        content.addSubview(hintLabel)

        formatPopup.addItems(withTitles: ["MP4", "GIF"])
        formatPopup.target = self
        formatPopup.action = #selector(formatChanged)
        content.addSubview(formatPopup)

        let export = NSButton(title: "导出…", target: self, action: #selector(exportTapped))
        export.bezelStyle = .rounded
        export.keyEquivalent = "\r"
        export.tag = 101
        content.addSubview(export)

        let reveal = NSButton(title: "在访达中显示", target: self, action: #selector(revealTapped))
        reveal.bezelStyle = .rounded
        reveal.tag = 102
        content.addSubview(reveal)

        let close = NSButton(title: "关闭", target: self, action: #selector(closeTapped))
        close.bezelStyle = .rounded
        close.keyEquivalent = "\u{1b}"
        close.tag = 103
        content.addSubview(close)

        // 图层编辑
        _ = layerAddRow
        content.addSubview(layerAddRow)
        for (i, kind) in VLayer.Kind.allCases.enumerated() {
            let b = NSButton(title: "＋\(kind.title)", target: self, action: #selector(addLayerTapped(_:)))
            b.bezelStyle = .rounded
            b.tag = 300 + i
            b.controlSize = .small
            b.font = .systemFont(ofSize: 11)
            layerAddRow.addSubview(b)
            layerAddButtons.append(b)
        }
        layerTitle.font = .systemFont(ofSize: 11, weight: .medium)
        layerTitle.textColor = .secondaryLabelColor
        content.addSubview(layerTitle)

        layerSlider.target = self
        layerSlider.action = #selector(layerSliderChanged)
        layerSlider.isContinuous = true
        content.addSubview(layerSlider)

        layerValue.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        layerValue.textColor = .secondaryLabelColor
        content.addSubview(layerValue)

        layerText.font = .systemFont(ofSize: 12)
        layerText.target = self
        layerText.action = #selector(layerTextChanged)
        content.addSubview(layerText)

        copyVideoButton.target = self
        copyVideoButton.action = #selector(copyVideoTapped)
        copyVideoButton.bezelStyle = .rounded
        copyVideoButton.tag = 104
        content.addSubview(copyVideoButton)

        deleteButton.target = self
        deleteButton.action = #selector(deleteLayerTapped)
        deleteButton.bezelStyle = .rounded
        deleteButton.controlSize = .small
        content.addSubview(deleteButton)

        drawBar.wantsLayer = true
        drawBar.layer?.backgroundColor = NSColor(srgbRed: 0.129, green: 0.133, blue: 0.149, alpha: 1).cgColor
        drawBar.layer?.cornerRadius = 8
        drawBar.layer?.borderWidth = 0.5
        drawBar.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        content.addSubview(drawBar)

        shapeBar.selectedIndex = 0
        headBar.isHidden = true
        shapeBar.onSelect = { [weak self] i in self?.shapeChanged(i) }
        styleBar.onSelect = { [weak self] i in self?.styleChanged(i) }
        headBar.onSelect = { [weak self] i in self?.headChanged(i) }
        for v in [shapeBar, styleBar, headBar] { drawBar.addSubview(v) }

        colorWell.color = pendingColor
        colorWell.target = self
        colorWell.action = #selector(colorWellChanged)
        drawBar.addSubview(colorWell)

        drawTip.font = .systemFont(ofSize: 11)
        drawTip.textColor = .tertiaryLabelColor
        drawTip.lineBreakMode = .byTruncatingTail
        content.addSubview(drawTip)

        previewView.onCanvasDown = { [weak self] p in self?.canvasDown(p) ?? false }
        previewView.onCanvasDrag = { [weak self] p in self?.canvasDrag(p) }
        previewView.onCanvasUp = { [weak self] p in self?.canvasUp(p) ?? false }

        layerOverlay.selectedDraw = nil

        layerTrack.onSelect = { [weak self] i in
            self?.selectedLayer = i
            self?.refreshInspector()
        }
        layerTrack.onChange = { [weak self] i, start, dur in
            guard let self, i < self.layers.count else { return }
            self.layers[i].start = start
            self.layers[i].duration = dur
            self.layerOverlay.layers = self.layers
            self.layerOverlay.currentTime = CMTimeGetSeconds(self.player.currentTime())
            self.refreshInspector()
        }
        content.addSubview(layerTrack)

        content.layoutHandler = { [weak self] in
            guard let self else { return }
            self.layout(in: content)
        }
        layout(in: content)

        if let w = window as? EditorWindow {
            w.onKey = { [weak self] code in
                guard let self else { return false }
                switch code {
                case 49: self.togglePlay(); return true
                case 123: self.seek(by: -0.5); return true
                case 124: self.seek(by: 0.5); return true
                default: return false
                }
            }
        }

        loadMeta()
        observePlayer()
        NotificationCenter.default.addObserver(self, selector: #selector(didPlayToEnd),
                                               name: .AVPlayerItemDidPlayToEndTime,
                                               object: player.currentItem)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 布局

    private func layout(in content: NSView) {
        let W = content.bounds.width
        let H = content.bounds.height
        let pad: CGFloat = 14
        let panelW: CGFloat = 300
        let previewW = W - pad * 3 - panelW
        _ = previewW

        var y = H - pad - 30
        for v in content.subviews where [101, 102, 103, 104].contains(v.tag) {
            v.frame = NSRect(x: W - pad - panelW, y: y, width: panelW, height: 30)
            y -= 38
        }
        formatPopup.frame = NSRect(x: W - pad - panelW, y: y, width: 120, height: 28)
        hintLabel.frame = NSRect(x: W - pad - panelW + 130, y: y + 5, width: panelW - 130, height: 18)
        infoLabel.frame = NSRect(x: W - pad - panelW, y: y - 30, width: panelW, height: 20)

        playButton.frame = NSRect(x: pad, y: 148, width: 76, height: 28)
        timeLabel.frame = NSRect(x: pad + 86, y: 154, width: 260, height: 20)
        layerTrack.frame = NSRect(x: pad, y: 78, width: W - pad * 2, height: 62)
        timeline.frame = NSRect(x: pad, y: 20, width: W - pad * 2, height: 52)

        // 右侧面板：图层区
        let bw = (panelW - 3 * 6) / 2
        // 信息行在 y-30，按钮区从它下面开始（5 个按钮排 3 行）
        layerAddRow.frame = NSRect(x: W - pad - panelW, y: y - 30 - 12 - 84, width: panelW, height: 84)
        for (i, b) in layerAddButtons.enumerated() {
            let row = i / 2, col = i % 2
            b.frame = NSRect(x: CGFloat(col) * (bw + 6), y: 60 - CGFloat(row) * 28, width: bw, height: 24)
        }
        y -= 30 + 12 + 84 + 10
        layerTitle.frame = NSRect(x: W - pad - panelW, y: y, width: panelW, height: 18)
        layerText.frame = NSRect(x: W - pad - panelW, y: y - 28, width: panelW, height: 24)
        layerSlider.frame = NSRect(x: W - pad - panelW, y: y - 56, width: panelW - 54, height: 20)
        layerValue.frame = NSRect(x: W - pad - 52, y: y - 56, width: 52, height: 18)
        deleteButton.frame = NSRect(x: W - pad - panelW, y: y - 88, width: 100, height: 24)

        // 画面标注：深色参数条（形状 / 线型 / 箭头朝向 + 颜色）
        barTopAnchor = y - 130
        let barH: CGFloat = headBar.isHidden ? 68 : 96
        var barY = barTopAnchor - barH
        if barY < 10 { barY = 10 }
        drawBar.frame = NSRect(x: W - pad - panelW, y: barY, width: panelW, height: barH)
        let inner = drawBar.bounds.insetBy(dx: 8, dy: 8)
        var rowY = inner.maxY - 22
        shapeBar.frame = NSRect(x: inner.minX, y: rowY, width: inner.width - 44, height: 22)
        colorWell.frame = NSRect(x: inner.maxX - 38, y: rowY, width: 38, height: 22)
        rowY -= 28
        styleBar.frame = NSRect(x: inner.minX, y: rowY, width: inner.width, height: 22)
        rowY -= 28
        headBar.frame = NSRect(x: inner.minX, y: rowY, width: inner.width, height: 22)
        drawTip.frame = NSRect(x: W - pad - panelW, y: barY - 20, width: panelW, height: 16)
        previewView.frame = NSRect(x: pad, y: 182, width: previewW, height: max(120, H - 182 - pad))
        layerOverlay.frame = previewView.bounds
    }

    // MARK: - 载入

    private func loadMeta() {
        asset.loadValuesAsynchronously(forKeys: ["duration", "tracks"]) { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.duration = CMTimeGetSeconds(self.asset.duration)
                self.trimStart = 0
                self.trimEnd = self.duration
                self.timeline.duration = self.duration
                self.timeline.trimStart = 0
                self.timeline.trimEnd = self.duration
                self.timeline.playhead = 1e9  // 等播放器就绪再定
                var text = "\(self.fmt(self.duration))"
                if let track = self.asset.tracks(withMediaType: .video).first {
                    let s = track.naturalSize
                    text += " · \(Int(s.width))×\(Int(s.height))"
                    let transformed = s.applying(track.preferredTransform)
                    self.videoSize = CGSize(width: abs(transformed.width), height: abs(transformed.height))
                }
                self.layerOverlay.videoSize = self.videoSize
                self.previewView.videoSize = self.videoSize
                self.layerTrack.duration = self.duration
                if let attrs = try? FileManager.default.attributesOfItem(atPath: self.url.path),
                   let bytes = attrs[.size] as? Int {
                    text += "  ·  " + String(format: "%.1f MB", Double(bytes) / 1_048_576)
                }
                self.infoLabel.stringValue = text
                self.timeline.needsDisplay = true
                self.refreshTimeLabel()
            }
        }
    }

    private func observePlayer() {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] t in
            guard let self else { return }
            let s = CMTimeGetSeconds(t)
            if s.isFinite {
                self.timeline.playhead = s
                self.timeline.needsDisplay = true
                self.layerTrack.playhead = s
                self.layerOverlay.currentTime = s
                self.applyPreviewZoom(at: s)
                self.refreshTimeLabel()
            }
        }
    }

    private func refreshTimeLabel() {
        let cur = CMTimeGetSeconds(player.currentTime())
        let a = fmt(cur.isFinite ? cur : 0)
        let b = fmt(duration)
        let sel = trimEnd - trimStart
        timeLabel.stringValue = "\(a) / \(b)" + (sel > 0.05 ? "   ·   选中 \(fmt(sel))" : "")
        playButton.title = player.rate > 0.01 ? "暂停" : "播放"
    }

    private func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00.0" }
        let m = Int(s) / 60
        let sec = s - Double(m * 60)
        return String(format: "%d:%04.1f", m, sec)
    }

    // MARK: - 操作

    @objc private func togglePlay() {
        if player.rate > 0.01 {
            player.pause()
        } else {
            let cur = CMTimeGetSeconds(player.currentTime())
            if cur >= trimEnd - 0.05 || cur < trimStart - 0.05 {
                player.seek(to: CMTime(seconds: trimStart, preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
            }
            player.play()
        }
        refreshTimeLabel()
    }

    private func seek(by delta: Double) {
        let cur = CMTimeGetSeconds(player.currentTime())
        let target = min(trimEnd, max(trimStart, cur + delta))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    @objc private func didPlayToEnd() {
        player.pause()
        player.seek(to: CMTime(seconds: trimStart, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        refreshTimeLabel()
    }

    @objc private func formatChanged() {}

    @objc private func revealTapped() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func closeTapped() {
        window.close()
    }

    @objc private func exportTapped() {
        let isGIF = formatPopup.indexOfSelectedItem == 1
        let base = url.deletingPathExtension().lastPathComponent
        let panel = NSSavePanel()
        SaveDir.apply(to: panel, fallback: url.deletingLastPathComponent())
        panel.nameFieldStringValue = "\(base) 剪辑.\(isGIF ? "gif" : "mp4")"
        panel.canCreateDirectories = true
        panel.title = isGIF ? "导出 GIF" : "导出 MP4"
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, let dest = panel.url, let self else { return }
            SaveDir.note(dest)
            Toast.show(isGIF ? "正在导出 GIF…" : "正在导出 MP4…", duration: 1.6)
            let composed = VEComposition.build(asset: self.asset,
                                              trimStart: self.trimStart,
                                              trimEnd: max(self.trimStart + 0.2, self.trimEnd),
                                              layers: self.layers)
            if isGIF {
                GIFExporter.export(built: composed, to: dest) { err in
                    DispatchQueue.main.async {
                        if let err {
                            self.alert("GIF 导出失败", err)
                        } else {
                            Toast.show("已导出：\(dest.lastPathComponent)", duration: 2.6)
                            NSWorkspace.shared.activateFileViewerSelecting([dest])
                        }
                    }
                }
            } else {
                MovieExporter.export(built: composed, to: dest) { err in
                    DispatchQueue.main.async {
                        if let err {
                            self.alert("MP4 导出失败", err)
                        } else {
                            Toast.show("已导出：\(dest.lastPathComponent)", duration: 2.6)
                            NSWorkspace.shared.activateFileViewerSelecting([dest])
                        }
                    }
                }
            }
        }
    }

    private func alert(_ title: String, _ msg: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = msg
        a.addButton(withTitle: "好")
        a.runModal()
    }

    // MARK: - 图层操作

    @objc private func addLayerTapped(_ sender: NSButton) {
        let kind = VLayer.Kind(rawValue: sender.tag - 300) ?? .zoom
        let t = CMTimeGetSeconds(player.currentTime())
        let start = max(trimStart, min(trimEnd - 0.4, t.isFinite ? t : trimStart))
        let maxDur = max(0.4, trimEnd - start)
        var l = VLayer(kind: kind, start: start, duration: min(maxDur, 2.0))
        switch kind {
        case .zoom: l.scale = 1.8
        case .text: l.text = "文字"; l.fontSize = 30
        case .blur: l.opacity = 0.78
        case .speed: l.rate = 2.0
        case .freeze: l.duration = min(2.0, maxDur)
        case .draw:
            l.shape = .arrow
            l.stroke = pendingColor
            l.strokePx = pendingWidthPx
            l.dashed = pendingDashed
            l.head = pendingHead
            l.duration = min(3.0, maxDur)
        }
        layers.append(l)
        selectedLayer = layers.count - 1
        refreshLayers()
        refreshInspector()
    }

    @objc private func layerSliderChanged() {
        guard let i = selectedLayer, i < layers.count else { return }
        let v = CGFloat(layerSlider.doubleValue)
        switch layers[i].kind {
        case .zoom: layers[i].scale = v
        case .blur: layers[i].opacity = v
        case .speed: layers[i].rate = v
        case .freeze, .text: layers[i].fontSize = v
        case .draw: layers[i].strokePx = v
        }
        refreshLayers()
        refreshInspector()
    }

    @objc private func layerTextChanged() {
        guard let i = selectedLayer, i < layers.count, layers[i].kind == .text else { return }
        layers[i].text = layerText.stringValue.isEmpty ? "文字" : layerText.stringValue
        refreshLayers()
    }

    // MARK: - 画面标注

    private var currentTime: Double {
        let t = CMTimeGetSeconds(player.currentTime())
        return t.isFinite ? t : trimStart
    }

    private func shapeChanged(_ i: Int) {
        if i <= 0 {
            pendingShape = nil
            headBar.isHidden = true
            relayoutBar()
            drawTip.stringValue = "选形状后在预览上拖一下，就画出一条标注"
            return
        }
        let shape = VShape(rawValue: i - 1) ?? .arrow
        pendingShape = shape
        headBar.isHidden = shape != .arrow
        relayoutBar()
        drawTip.stringValue = "拖一下画\(shape.title)；画出后可拖动挪位置，空格播放"
        // 只决定「下一笔」画什么，不改已经画好的那一笔的形状——改形状等于换了个标注，容易误操作
        if let sel = selectedLayer, sel < layers.count, layers[sel].kind == .draw {
            headBar.isHidden = layers[sel].shape != .arrow
        }
        refreshLayers()
    }

    /// 箭头朝向那一行只在画箭头时出现，条子的高度跟着变
    private func relayoutBar() {
        if let content = window.contentView { layout(in: content) }
    }

    private func styleChanged(_ i: Int) {
        pendingDashed = i == 1
        if let sel = selectedLayer, sel < layers.count, layers[sel].kind == .draw {
            layers[sel].dashed = pendingDashed
            refreshLayers()
        }
    }

    private func headChanged(_ i: Int) {
        pendingHead = i
        if let sel = selectedLayer, sel < layers.count, layers[sel].kind == .draw {
            layers[sel].head = i
            refreshLayers()
        }
    }

    @objc private func colorWellChanged() {
        pendingColor = colorWell.color
        if let sel = selectedLayer, sel < layers.count, layers[sel].kind == .draw {
            layers[sel].stroke = colorWell.color
            refreshLayers()
        }
    }

    private func canvasDown(_ p: CGPoint) -> Bool {
        // 先看点没点中已有标注（按图层顺序倒着找，最新的优先）
        let t = currentTime
        for i in layers.indices.reversed() where layers[i].kind == .draw {
            let l = layers[i]
            guard l.start <= t && t <= l.end else { continue }
            guard VDraw.bounds(l).contains(p) else { continue }
            selectedLayer = i
            moveFrom = p
            moveOrigin = (l.p1, l.p2)
            refreshLayers()
            refreshInspector()
            return true
        }
        guard let shape = pendingShape else { return false }
        let start = max(trimStart, min(trimEnd - 0.2, t))
        var l = VLayer(kind: .draw, start: start, duration: min(3.0, max(0.3, trimEnd - start)))
        l.shape = shape
        l.p1 = p
        l.p2 = p
        l.stroke = pendingColor
        l.strokePx = pendingWidthPx
        l.dashed = pendingDashed
        l.head = pendingHead
        draftLayer = l
        layerOverlay.draft = l
        return true
    }

    private func canvasDrag(_ p: CGPoint) {
        if var d = draftLayer {
            d.p2 = p
            draftLayer = d
            layerOverlay.draft = d
            return
        }
        if let i = selectedLayer, i < layers.count, let from = moveFrom, let o = moveOrigin {
            let dx = p.x - from.x, dy = p.y - from.y
            layers[i].p1 = CGPoint(x: o.0.x + dx, y: o.0.y + dy)
            layers[i].p2 = CGPoint(x: o.1.x + dx, y: o.1.y + dy)
            refreshLayers()
        }
    }

    private func canvasUp(_ p: CGPoint) -> Bool {
        if let d = draftLayer {
            draftLayer = nil
            layerOverlay.draft = nil
            // 只是点了一下（没拖开）就当没画
            let dx = abs(d.p2.x - d.p1.x), dy = abs(d.p2.y - d.p1.y)
            guard dx > 0.005 || dy > 0.005 else { return true }
            layers.append(d)
            selectedLayer = layers.count - 1
            refreshLayers()
            refreshInspector()
            return true
        }
        if moveFrom != nil {
            moveFrom = nil
            moveOrigin = nil
            refreshLayers()
            refreshInspector()
            return true
        }
        return false
    }

    @objc private func copyVideoTapped() {
        Toast.show("正在合成视频…", duration: 1.4)
        let built = VEComposition.build(asset: asset, trimStart: trimStart,
                                        trimEnd: max(trimStart + 0.2, trimEnd), layers: layers)
        let dest = VideoClipboard.tempURL()
        MovieExporter.export(built: built, to: dest) { [weak self] err in
            DispatchQueue.main.async {
                guard let self else { return }
                if let err { self.alert("拷贝失败", err); return }
                if VideoClipboard.copy(dest) {
                    Toast.show("已拷贝视频，去微信里 ⌘V 粘贴", duration: 2.6)
                } else {
                    self.alert("拷贝失败", "系统剪贴板没接收这个视频，可以改用「导出…」。")
                }
            }
        }
    }

    func debugCopyVideo(done: @escaping (Bool, String) -> Void) {
        let built = VEComposition.build(asset: asset, trimStart: trimStart,
                                        trimEnd: max(trimStart + 0.2, trimEnd), layers: layers)
        let dest = VideoClipboard.tempURL()
        MovieExporter.export(built: built, to: dest) { err in
            DispatchQueue.main.async {
                if let err { done(false, err); return }
                let ok = VideoClipboard.copy(dest)
                done(ok, dest.path)
            }
        }
    }

    @objc private func deleteLayerTapped() {
        guard let i = selectedLayer, i < layers.count else { return }
        layers.remove(at: i)
        selectedLayer = layers.isEmpty ? nil : min(i, layers.count - 1)
        refreshLayers()
        refreshInspector()
    }

    private func refreshLayers() {
        layerTrack.layers = layers
        layerTrack.selected = selectedLayer
        layerOverlay.layers = layers
        if let i = selectedLayer, i < layers.count, layers[i].kind == .draw {
            layerOverlay.selectedDraw = i
        } else {
            layerOverlay.selectedDraw = nil
        }
        layerTrack.needsDisplay = true
        applyPreviewZoom(at: CMTimeGetSeconds(player.currentTime()))
    }

    private func refreshInspector() {
        guard let i = selectedLayer, i < layers.count else {
            layerTitle.stringValue = "图层：未选中"
            layerValue.stringValue = ""
            layerText.isHidden = true
            layerSlider.isHidden = true
            return
        }
        let l = layers[i]
        layerTitle.stringValue = "图层：\(l.kind.title)  \(fmt(l.start))→\(fmt(l.end))"
        layerText.isHidden = l.kind != .text
        if l.kind == .draw {
            shapeBar.selectedIndex = l.shape.rawValue + 1
            styleBar.selectedIndex = l.dashed ? 1 : 0
            headBar.selectedIndex = min(3, max(0, l.head))
            let wantHidden = l.shape != .arrow
            if wantHidden != headBar.isHidden { headBar.isHidden = wantHidden; relayoutBar() }
            colorWell.color = l.stroke
            pendingShape = l.shape
            pendingDashed = l.dashed
            pendingHead = l.head
            pendingColor = l.stroke
            pendingWidthPx = l.strokePx
        } else if pendingShape == nil {
            shapeBar.selectedIndex = 0
        }
        layerText.stringValue = l.text
        layerSlider.isHidden = (l.kind == .text)
        if l.kind != .text {
            switch l.kind {
            case .zoom:
                layerSlider.minValue = 1.2; layerSlider.maxValue = 4.0
                layerSlider.doubleValue = Double(l.scale)
                layerValue.stringValue = String(format: "%.1f×", l.scale)
            case .blur:
                layerSlider.minValue = 0.2; layerSlider.maxValue = 1.0
                layerSlider.doubleValue = Double(l.opacity)
                layerValue.stringValue = String(format: "%d%%", Int(l.opacity * 100))
            case .speed:
                layerSlider.minValue = 0.25; layerSlider.maxValue = 4.0
                layerSlider.doubleValue = Double(l.rate)
                layerValue.stringValue = String(format: "%.2f×", l.rate)
            case .freeze:
                layerSlider.minValue = 0.3; layerSlider.maxValue = 5.0
                layerSlider.doubleValue = Double(l.fontSize)
                layerValue.stringValue = String(format: "%.1fs", l.fontSize)
            case .draw:
                layerSlider.minValue = 2; layerSlider.maxValue = 60
                layerSlider.doubleValue = Double(l.strokePx)
                layerValue.stringValue = "线宽 \(Int(l.strokePx)) px"
            case .text:
                break
            }
        } else {
            layerValue.stringValue = String(format: "%.0f pt", l.fontSize)
        }
    }

    /// 预览：当前时间有缩放图层就放大预览层（细节靠导出烧进画面）
    private func applyPreviewZoom(at t: Double) {
        var scale: CGFloat = 1
        var focus = CGPoint(x: 0.5, y: 0.5)
        for l in layers where l.kind == .zoom && t >= l.start && t <= l.end {
            // 0.3s 缓动进出
            let fade = 0.3
            var k: CGFloat = 1
            if t < l.start + fade { k = CGFloat((t - l.start) / fade) }
            else if t > l.end - fade { k = CGFloat((l.end - t) / fade) }
            k = max(0, min(1, k))
            scale = 1 + (l.scale - 1) * k
            focus = l.focus
            break
        }
        previewView.setZoom(scale: scale, focus: focus)
    }

    // MARK: - 调试

    func debugSetTrim(_ a: Double, _ b: Double) {
        trimStart = a
        trimEnd = b
        timeline.trimStart = a
        timeline.trimEnd = b
        refreshTimeLabel()
    }

    func debugExportMP4(_ dest: URL, done: @escaping (String?) -> Void) {
        let built = VEComposition.build(asset: asset, trimStart: trimStart,
                                        trimEnd: max(trimStart + 0.2, trimEnd), layers: layers)
        MovieExporter.export(built: built, to: dest) { err in
            DispatchQueue.main.async { done(err) }
        }
    }

    func debugExportGIF(_ dest: URL, done: @escaping (String?) -> Void) {
        let built = VEComposition.build(asset: asset, trimStart: trimStart,
                                        trimEnd: max(trimStart + 0.2, trimEnd), layers: layers)
        GIFExporter.export(built: built, to: dest) { err in
            DispatchQueue.main.async { done(err) }
        }
    }

    /// 调试：图层摘要
    func debugLayerSummary() -> [String] {
        layers.map { l in
            String(format: "%@ shape=%d p1=(%.2f,%.2f) p2=(%.2f,%.2f) dash=%d head=%d w=%.0f",
                   l.kind.title, l.shape.rawValue, l.p1.x, l.p1.y, l.p2.x, l.p2.y,
                   l.dashed ? 1 : 0, l.head, l.strokePx)
        }
    }

    /// 调试：模拟一次拖拽画标注，返回 (图层数, 起点, 终点)
    func debugSimulateDraw(_ shape: VShape, from a: CGPoint, to b: CGPoint) -> (Int, CGPoint, CGPoint) {
        shapeBar.selectedIndex = shape.rawValue + 1
        shapeChanged(shape.rawValue + 1)
        _ = canvasDown(a)
        canvasDrag(b)
        _ = canvasUp(b)
        guard let i = selectedLayer, i < layers.count else { return (layers.count, .zero, .zero) }
        return (layers.count, layers[i].p1, layers[i].p2)
    }

    /// 调试：加几条标注（供 --test-editor-draw 用）
    func debugAddDrawLayers() {
        let specs: [(VShape, CGPoint, CGPoint, NSColor, CGFloat)] = [
            (.arrow, CGPoint(x: 0.10, y: 0.86), CGPoint(x: 0.42, y: 0.66), NSColor.systemRed, 8),
            (.arrow, CGPoint(x: 0.52, y: 0.86), CGPoint(x: 0.86, y: 0.86), NSColor.systemOrange, 6),
            (.rect, CGPoint(x: 0.50, y: 0.58), CGPoint(x: 0.72, y: 0.38), NSColor.systemYellow, 6),
            (.ellipse, CGPoint(x: 0.74, y: 0.58), CGPoint(x: 0.92, y: 0.38), NSColor.systemGreen, 6),
            (.highlight, CGPoint(x: 0.10, y: 0.24), CGPoint(x: 0.55, y: 0.24), NSColor.systemYellow, 26),
        ]
        for (i, s) in specs.enumerated() {
            var l = VLayer(kind: .draw, start: 0, duration: 3.0)
            l.shape = s.0; l.p1 = s.1; l.p2 = s.2; l.stroke = s.3; l.strokePx = s.4
            if i == 1 { l.head = 2 }        // 双箭头
            if i == 2 { l.dashed = true }   // 虚线矩形
            if i == 4 { l.dashed = true }   // 虚线高亮
            layers.append(l)
        }
        selectedLayer = 1
        refreshLayers()
        refreshInspector()
    }

    /// 调试：批量加图层（供 --test-editor 用）
    func debugAddLayers(_ specs: [(VLayer.Kind, Double, Double)]) {
        for (kind, start, dur) in specs {
            var l = VLayer(kind: kind, start: start, duration: dur)
            switch kind {
            case .zoom: l.scale = 2.0
            case .text: l.text = "SnipSpot"
            case .blur: l.opacity = 0.8
            case .speed: l.rate = 2.0
            case .freeze: break
            case .draw: l.shape = .arrow
            }
            layers.append(l)
        }
        selectedLayer = layers.isEmpty ? nil : 0
        refreshLayers()
        refreshInspector()
    }

    func windowWillClose(_ notification: Notification) {
        player.pause()
        if let t = timeObserver { player.removeTimeObserver(t) }
        timeObserver = nil
        NotificationCenter.default.removeObserver(self)
        VideoEditor.all.removeAll { $0 === self }
    }

    func windowDidResize(_ notification: Notification) {
        if let content = window.contentView { layout(in: content) }
    }
}

final class EditorWindow: NSWindow {
    var onKey: ((UInt16) -> Bool)?
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        if onKey?(event.keyCode) == true { return }
        super.keyDown(with: event)
    }
}

final class EditorContent: NSView {
    var layoutHandler: (() -> Void)?
    override func layout() {
        super.layout()
        layoutHandler?()
    }
}

// MARK: - 预览视图

final class PreviewLayerView: NSView {
    var onClick: (() -> Void)?

    /// 画面标注交互：坐标是归一化的（0..1，左下原点）
    var onCanvasDown: ((CGPoint) -> Bool)?
    var onCanvasDrag: ((CGPoint) -> Void)?
    var onCanvasUp: ((CGPoint) -> Bool)?
    var videoSize = CGSize(width: 16, height: 9) { didSet { needsDisplay = true } }

    private var pressPoint: NSPoint?
    private var lastNorm: CGPoint?
    private var canvasDragging = false
    private var dragStarted = false

    /// 预览里画面（等比居中）的实际矩形
    private var videoRect: NSRect {
        guard videoSize.width > 1, videoSize.height > 1 else { return bounds }
        let s = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let w = videoSize.width * s, h = videoSize.height * s
        return NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    private func norm(_ p: NSPoint) -> CGPoint? {
        let vr = videoRect
        guard vr.width > 1, vr.height > 1, vr.contains(p) else { return nil }
        return CGPoint(x: min(1, max(0, (p.x - vr.minX) / vr.width)),
                       y: min(1, max(0, (p.y - vr.minY) / vr.height)))
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        pressPoint = p
        canvasDragging = false
        dragStarted = false
        if let n = norm(p) {
            lastNorm = n
            if onCanvasDown?(n) == true { canvasDragging = true }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard canvasDragging else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard let n = norm(p) else { return }
        dragStarted = true
        lastNorm = n
        onCanvasDrag?(n)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressPoint = nil; lastNorm = nil; canvasDragging = false; dragStarted = false }
        if canvasDragging {
            let p = convert(event.locationInWindow, from: nil)
            _ = onCanvasUp?(norm(p) ?? lastNorm ?? CGPoint(x: 0, y: 0))
            return
        }
        if onCanvasUp?(CGPoint(x: 0, y: 0)) == true { return }
        onClick?()
    }
    var player: AVPlayer? {
        didSet {
            layer?.addSublayer(playerLayer)
            playerLayer.player = player
        }
    }
    private let playerLayer = AVPlayerLayer()
    private var zoomScale: CGFloat = 1
    private var zoomFocus = CGPoint(x: 0.5, y: 0.5)

    override func makeBackingLayer() -> CALayer { CALayer() }

    override func layout() {
        super.layout()
        layoutPlayer()
    }

    func setZoom(scale: CGFloat, focus: CGPoint) {
        if abs(scale - zoomScale) < 0.001, focus == zoomFocus { return }
        zoomScale = max(0.2, scale)
        zoomFocus = focus
        layoutPlayer()
    }

    private func layoutPlayer() {
        let b = bounds
        guard b.width > 1, b.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.videoGravity = .resizeAspect
        playerLayer.bounds = CGRect(origin: .zero, size: b.size)
        let fx = min(1, max(0, zoomFocus.x)), fy = min(1, max(0, zoomFocus.y))
        playerLayer.anchorPoint = CGPoint(x: fx, y: 1 - fy)
        playerLayer.position = CGPoint(x: b.width * fx, y: b.height * (1 - fy))
        playerLayer.transform = CATransform3DMakeScale(zoomScale, zoomScale, 1)
        CATransaction.commit()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - 时间轴

final class TimelineView: NSView {
    var duration: Double = 0 { didSet { needsDisplay = true } }
    var trimStart: Double = 0 { didSet { needsDisplay = true } }
    var trimEnd: Double = 0 { didSet { needsDisplay = true } }
    var playhead: Double = 0 { didSet { needsDisplay = true } }

    var onSeek: ((Double) -> Void)?
    var onTrim: ((Double, Double) -> Void)?

    private var dragging: Drag = .none
    private enum Drag { case none, start, end, playhead }

    private let handleW: CGFloat = 10

    override var isFlipped: Bool { false }

    private var trackRect: NSRect {
        NSRect(x: handleW, y: bounds.midY - 14, width: max(10, bounds.width - handleW * 2), height: 28)
    }

    private func x(for t: Double) -> CGFloat {
        guard duration > 0 else { return trackRect.minX }
        let f = max(0, min(1, t / duration))
        return trackRect.minX + CGFloat(f) * trackRect.width
    }

    private func time(at p: CGFloat) -> Double {
        guard trackRect.width > 1 else { return 0 }
        let f = max(0, min(1, (p - trackRect.minX) / trackRect.width))
        return Double(f) * duration
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = trackRect
        // 轨道
        NSColor(white: 0.5, alpha: 0.16).setFill()
        NSBezierPath(roundedRect: track, xRadius: 7, yRadius: 7).fill()

        guard duration > 0 else { return }
        // 未选中部分压灰
        let s = x(for: trimStart), e = x(for: trimEnd)
        NSColor(white: 0.0, alpha: 0.18).setFill()
        NSRect(x: track.minX, y: track.minY, width: max(0, s - track.minX), height: track.height).fill()
        NSRect(x: e, y: track.minY, width: max(0, track.maxX - e), height: track.height).fill()

        // 选中段
        let accent = NSColor(srgbRed: 0.64, green: 0.45, blue: 0.98, alpha: 1)
        accent.withAlphaComponent(0.35).setFill()
        NSBezierPath(roundedRect: NSRect(x: s, y: track.minY, width: max(1, e - s), height: track.height),
                     xRadius: 6, yRadius: 6).fill()
        accent.setStroke()
        let border = NSBezierPath(roundedRect: NSRect(x: s, y: track.minY, width: max(1, e - s), height: track.height),
                                  xRadius: 6, yRadius: 6)
        border.lineWidth = 1.5
        border.stroke()

        // 两侧把手
        for hx in [s, e] {
            accent.setFill()
            let r = NSRect(x: hx - 3.5, y: track.minY - 5, width: 7, height: track.height + 10)
            NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSRect(x: hx - 0.75, y: track.midY - 5, width: 1.5, height: 10).fill()
        }

        // 播放头
        let px = x(for: min(max(playhead, 0), duration))
        NSColor.white.withAlphaComponent(0.95).setFill()
        NSRect(x: px - 1, y: track.minY - 8, width: 2, height: track.height + 16).fill()
        NSBezierPath(ovalIn: NSRect(x: px - 4, y: track.maxY + 9, width: 8, height: 8)).fill()

        // 刻度：起点 / 终点
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        ("0.0" as NSString).draw(at: NSPoint(x: track.minX, y: track.minY - 18), withAttributes: attrs)
        let endText = String(format: "%.1f", duration)
        let es = (endText as NSString).size(withAttributes: attrs)
        (endText as NSString).draw(at: NSPoint(x: track.maxX - es.width, y: track.minY - 18),
                                   withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard duration > 0 else { return }
        let s = x(for: trimStart), e = x(for: trimEnd)
        if abs(p.x - s) < 9 {
            dragging = .start
        } else if abs(p.x - e) < 9 {
            dragging = .end
        } else {
            dragging = .playhead
            let t = time(at: p.x)
            playhead = t
            onSeek?(t)
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard duration > 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        let t = time(at: p.x)
        switch dragging {
        case .start:
            trimStart = min(t, trimEnd - 0.3)
            trimStart = max(0, trimStart)
            onTrim?(trimStart, trimEnd)
        case .end:
            trimEnd = max(t, trimStart + 0.3)
            trimEnd = min(duration, trimEnd)
            onTrim?(trimStart, trimEnd)
        case .playhead:
            playhead = t
            onSeek?(t)
        case .none:
            break
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragging = .none
    }
}

// MARK: - 导出

enum MovieExporter {
    /// 无图层时走原来的直通导出
    static func export(asset: AVAsset, range: CMTimeRange, to url: URL,
                       completion: @escaping (String?) -> Void) {
        try? FileManager.default.removeItem(at: url)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            completion("系统没有可用的导出器")
            return
        }
        session.outputURL = url
        session.outputFileType = .mp4
        session.timeRange = range
        session.exportAsynchronously {
            switch session.status {
            case .completed:
                completion(nil)
            default:
                completion(session.error?.localizedDescription ?? "未知错误")
            }
        }
    }

    /// 带图层：走合成 + 视频合成
    static func export(built: VEComposition.Result?, to url: URL,
                       completion: @escaping (String?) -> Void) {
        guard let built else {
            completion("素材读不出来，无法合成")
            return
        }
        try? FileManager.default.removeItem(at: url)
        guard let session = AVAssetExportSession(asset: built.composition,
                                                 presetName: AVAssetExportPresetHighestQuality) else {
            completion("系统没有可用的导出器")
            return
        }
        session.outputURL = url
        session.outputFileType = .mp4
        session.videoComposition = built.videoComposition
        session.timeRange = CMTimeRange(start: .zero, duration: built.duration)
        session.exportAsynchronously {
            switch session.status {
            case .completed:
                completion(nil)
            default:
                completion(session.error?.localizedDescription ?? "未知错误")
            }
        }
    }
}

enum GIFExporter {
    static func export(built: VEComposition.Result?, to url: URL,
                       completion: @escaping (String?) -> Void) {
        guard let built else {
            completion("素材读不出来，无法合成")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let gen = AVAssetImageGenerator(asset: built.composition)
            gen.videoComposition = built.videoComposition
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            gen.maximumSize = CGSize(width: 720, height: 720)

            try? FileManager.default.removeItem(at: url)
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL,
                                                             UTType.gif.identifier as CFString,
                                                             0, nil) else {
                completion("建不了 GIF 文件")
                return
            }
            let fps: Double = 12
            let total = max(0.2, CMTimeGetSeconds(built.duration))
            let frames = max(1, Int(total * fps))
            CGImageDestinationSetProperties(dest, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
            ] as CFDictionary)
            let frameProps = [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / fps]
            ] as CFDictionary
            var added = 0
            for i in 0..<frames {
                let t = CMTime(seconds: Double(i) / fps, preferredTimescale: 600)
                if let cg = try? gen.copyCGImage(at: t, actualTime: nil) {
                    CGImageDestinationAddImage(dest, cg, frameProps)
                    added += 1
                }
            }
            guard added > 0 else {
                completion("这一段的画面没取到")
                return
            }
            completion(CGImageDestinationFinalize(dest) ? nil : "GIF 写入失败")
        }
    }

    static func export(asset: AVAsset, range: CMTimeRange, to url: URL,
                       completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            gen.maximumSize = CGSize(width: 720, height: 720)

            try? FileManager.default.removeItem(at: url)
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL,
                                                             UTType.gif.identifier as CFString,
                                                             0, nil) else {
                completion("建不了 GIF 文件")
                return
            }
            let fps: Double = 12
            let total = max(0.2, range.duration.seconds)
            let frames = max(1, Int(total * fps))
            CGImageDestinationSetProperties(dest, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
            ] as CFDictionary)
            let frameProps = [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / fps]
            ] as CFDictionary
            var added = 0
            for i in 0..<frames {
                let t = CMTimeAdd(range.start, CMTime(seconds: Double(i) / fps, preferredTimescale: 600))
                if let cg = try? gen.copyCGImage(at: t, actualTime: nil) {
                    CGImageDestinationAddImage(dest, cg, frameProps)
                    added += 1
                }
            }
            guard added > 0 else {
                completion("这一段的画面没取到")
                return
            }
            if CGImageDestinationFinalize(dest) {
                completion(nil)
            } else {
                completion("GIF 写入失败")
            }
        }
    }
}

// MARK: - 剪贴板视频（微信直接粘）

enum VideoClipboard {
    /// 临时导出位置：~/Library/Application Support/SnipSpot/copy/
    static func tempURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SnipSpot/copy", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // 只留最近 6 个，别把磁盘堆满
        if let old = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let sorted = old.sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            for f in sorted.dropFirst(6) { try? FileManager.default.removeItem(at: f) }
        }
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        return base.appendingPathComponent("SnipSpot \(df.string(from: Date())).mp4")
    }

    /// 以「文件 URL」形式放进剪贴板：微信、QQ、邮件都能直接 ⌘V 当视频发出去
    @discardableResult
    static func copy(_ url: URL) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        let ok = pb.writeObjects([url as NSURL])
        // 兼容还在读旧格式的 App
        pb.setPropertyList([url.path], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
        return ok
    }
}
