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
        let previewH = max(160, H - 150)
        previewView.frame = NSRect(x: pad, y: H - previewH - pad,
                                   width: previewW, height: previewH)

        var y = H - pad - 30
        for v in content.subviews where [101, 102, 103].contains(v.tag) {
            v.frame = NSRect(x: W - pad - panelW, y: y, width: panelW, height: 30)
            y -= 38
        }
        formatPopup.frame = NSRect(x: W - pad - panelW, y: y, width: 120, height: 28)
        hintLabel.frame = NSRect(x: W - pad - panelW + 130, y: y + 5, width: panelW - 130, height: 18)
        infoLabel.frame = NSRect(x: W - pad - panelW, y: y - 30, width: panelW, height: 20)

        playButton.frame = NSRect(x: pad, y: 84, width: 76, height: 28)
        timeLabel.frame = NSRect(x: pad + 86, y: 90, width: 200, height: 20)
        timeline.frame = NSRect(x: pad, y: 20, width: W - pad * 2, height: 58)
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
                }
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
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(base) 剪辑.\(isGIF ? "gif" : "mp4")"
        panel.canCreateDirectories = true
        panel.title = isGIF ? "导出 GIF" : "导出 MP4"
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .OK, let dest = panel.url, let self else { return }
            let range = CMTimeRange(start: CMTime(seconds: self.trimStart, preferredTimescale: 600),
                                    end: CMTime(seconds: max(self.trimStart + 0.2, self.trimEnd),
                                                preferredTimescale: 600))
            Toast.show(isGIF ? "正在导出 GIF…" : "正在导出 MP4…", duration: 1.6)
            if isGIF {
                GIFExporter.export(asset: self.asset, range: range, to: dest) { err in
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
                MovieExporter.export(asset: self.asset, range: range, to: dest) { err in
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

    // MARK: - 调试

    func debugSetTrim(_ a: Double, _ b: Double) {
        trimStart = a
        trimEnd = b
        timeline.trimStart = a
        timeline.trimEnd = b
        refreshTimeLabel()
    }

    func debugExportMP4(_ dest: URL, done: @escaping (String?) -> Void) {
        let range = CMTimeRange(start: CMTime(seconds: trimStart, preferredTimescale: 600),
                                end: CMTime(seconds: max(trimStart + 0.2, trimEnd), preferredTimescale: 600))
        MovieExporter.export(asset: asset, range: range, to: dest) { err in
            DispatchQueue.main.async { done(err) }
        }
    }

    func debugExportGIF(_ dest: URL, done: @escaping (String?) -> Void) {
        let range = CMTimeRange(start: CMTime(seconds: trimStart, preferredTimescale: 600),
                                end: CMTime(seconds: max(trimStart + 0.2, trimEnd), preferredTimescale: 600))
        GIFExporter.export(asset: asset, range: range, to: dest) { err in
            DispatchQueue.main.async { done(err) }
        }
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
    override func mouseDown(with event: NSEvent) { onClick?() }
    var player: AVPlayer? {
        didSet {
            layer?.addSublayer(playerLayer)
            playerLayer.player = player
        }
    }
    private let playerLayer = AVPlayerLayer()

    override func makeBackingLayer() -> CALayer { CALayer() }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
        playerLayer.videoGravity = .resizeAspect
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
}

enum GIFExporter {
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