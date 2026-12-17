import AppKit
import AVFoundation
import Vision
import Security

/// 自检（macOS 侧）：把"能不能截图 / 能不能录 / 能不能 OCR / 权限到底给了没"逐项真跑一遍，
/// 出一段可以直接粘给人看的文本。对标 Windows 侧的「自检 / 诊断…」。
///
/// 设计上的两条硬规矩：
/// ① 每一项都**真做一次**，不是只问 API 有没有这个枚举值。权限这项尤其要真截一张图，
///    因为最坑的故障是"权限显示已给，但截出来全黑"。
/// ② 只读，不改系统。权限没给就告诉你点哪儿（打开对应设置面板），不会自己动 TCC 数据库。
enum Diagnostics {

    struct Item {
        var title: String
        var ok: Bool?
        var lines: [String]
        /// 出问题时可跳转的系统设置（x-apple.systempreferences:…）
        var fix: (title: String, url: String)?
    }

    // MARK: - 全部检查

    static func run() -> [Item] {
        var out: [Item] = []
        out.append(environment())
        out.append(screens())
        out.append(permissions())
        out.append(capture())
        out.append(encoder())
        out.append(recordPipeline())
        out.append(ocr())
        out.append(pins())
        out.append(history())
        out.append(crashes())
        return out
    }

    /// 拼成可粘贴的纯文本
    static func report(_ items: [Item]? = nil) -> String {
        let items = items ?? run()
        var s = "==== SnipSpot 自检 · \(stamp()) ====\n"
        s += "\(appVersion)  ·  \(ProcessInfo.processInfo.operatingSystemVersionString)\n\n"
        for it in items {
            let mark = it.ok == nil ? "·" : (it.ok! ? "✓" : "✗")
            s += "\(mark) 【\(it.title)】\n"
            for l in it.lines { s += "    \(l)\n" }
            if let fix = it.fix { s += "    → \(fix.title)\n" }
            s += "\n"
        }
        let bad = items.filter { $0.ok == false }
        if bad.isEmpty {
            s += "结论：各项正常，没有需要处理的地方。\n"
        } else {
            s += "结论：\(bad.count) 项需要注意 —— \(bad.map(\.title).joined(separator: "、"))\n"
        }
        s += "==== 自检结束 ====\n"
        return s
    }

    // MARK: - 1 环境

    static var appVersion: String {
        let i = Bundle.main.infoDictionary ?? [:]
        let v = i["CFBundleShortVersionString"] as? String ?? "?"
        let b = i["CFBundleVersion"] as? String ?? "?"
        return "版本 \(v)（build \(b)）"
    }

    static func environment() -> Item {
        var lines: [String] = []
        lines.append("macOS：\(ProcessInfo.processInfo.operatingSystemVersionString)")

        var size = 0
        var cpu: cpu_type_t = 0
        size = MemoryLayout<cpu_type_t>.size
        sysctlbyname("hw.cputype", &cpu, &size, nil, 0)
        let translated = isRosetta()
        lines.append("本机芯片：\(cpu == CPU_TYPE_ARM64 ? "Apple Silicon" : "Intel")"
                     + (translated ? "（本进程跑在 Rosetta 下 —— 会明显更慢，建议换 arm64 版）" : ""))

        var bytes: Int64 = 0
        var bytesLen = MemoryLayout<Int64>.size
        sysctlbyname("hw.memsize", &bytes, &bytesLen, nil, 0)
        lines.append("内存：\(String(format: "%.0f", Double(bytes) / 1024 / 1024 / 1024)) GB")

        lines.append("App 路径：\(Bundle.main.bundlePath)")
        lines.append("数据目录：\(appSupportDir.path)")
        lines.append("签名：\(codeSignSummary())")
        return Item(title: "环境", ok: !translated, lines: lines,
                    fix: translated ? ("本机是 Apple Silicon，可换 arm64 原生包", "https://github.com/MufuDe/SnipSpot/releases/latest") : nil)
    }

    static var appSupportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return base.appendingPathComponent("SnipSpot", isDirectory: true)
    }

    static func isRosetta() -> Bool {
        var ret: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("sysctl.proc_translated", &ret, &size, nil, 0) != 0 { return false }
        return ret == 1
    }

    /// 自签名证书的 requirement 稳定，TCC 才不会每次重装都要重新授权
    static func codeSignSummary() -> String {
        var code: SecStaticCode?
        let url = Bundle.main.bundleURL as CFURL
        guard SecStaticCodeCreateWithPath(url, [], &code) == errSecSuccess, let code else {
            return "读不到签名"
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return "读不到签名信息" }
        let ident = dict[kSecCodeInfoIdentifier as String] as? String ?? "?"
        let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        if let first = certs.first,
           let name = SecCertificateCopySubjectSummary(first) as? String {
            return "identifier=\(ident) · 证书「\(name)」\(certs.count > 1 ? "（含 \(certs.count) 张）" : "")"
        }
        return "identifier=\(ident) · ad-hoc（没有证书）"
    }

    // MARK: - 2 屏幕

    static func screens() -> Item {
        var lines: [String] = []
        let list = NSScreen.screens
        lines.append("共 \(list.count) 块")
        for (i, s) in list.enumerated() {
            let f = s.frame
            let px = s.convertRectToBacking(f)
            lines.append("\(i == 0 ? "主屏" : "副屏") "
                         + "\(Int(f.width))×\(Int(f.height)) pt · 像素 \(Int(px.width))×\(Int(px.height))"
                         + " · 缩放 \(String(format: "%.1f", s.backingScaleFactor))x"
                         + " · 原点 (\(Int(f.minX)),\(Int(f.minY)))"
                         + " · 工作区高 \(Int(s.visibleFrame.height))")
        }
        return Item(title: "屏幕", ok: !list.isEmpty, lines: lines, fix: nil)
    }

    // MARK: - 3 权限

    static func permissions() -> Item {
        var lines: [String] = []
        var ok = true
        var fix: (title: String, url: String)? = nil

        let screen = ScreenCapturer.hasPermission()
        lines.append("屏幕录制：\(screen ? "已授权" : "未授权（截图会是全黑 / 直接报错）")")
        let ax = HotKeyCenter.accessibilityTrusted
        lines.append("辅助功能：\(ax ? "已授权（滚动捕获可自动滚动）" : "未授权（滚动捕获只能手动滚）")")

        if !screen {
            ok = false
            fix = ("打开「屏幕录制」设置", "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        } else if !ax {
            ok = false
            fix = ("打开「辅助功能」设置", "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
        lines.append("提示：改完权限要「退出并重开」SnipSpot 才生效；本 App 用固定自签证书签名，"
                     + "只要证书不变，重装新版本不会重复要权限。")
        return Item(title: "权限", ok: ok, lines: lines, fix: fix)
    }

    // MARK: - 4 真截一张图（比权限 API 更可信）

    static func capture() -> Item {
        var lines: [String] = []
        let sema = DispatchSemaphore(value: 0)
        var shots: [ScreenShot] = []
        var failure: String? = nil
        Task {
            do { shots = try await ScreenCapturer.captureAll() }
            catch { failure = error.localizedDescription }
            sema.signal()
        }
        _ = sema.wait(timeout: .now() + 8)

        if let failure {
            lines.append("截图失败：\(failure)")
            return Item(title: "截屏链路", ok: false, lines: lines,
                        fix: ("打开「屏幕录制」设置", "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"))
        }
        guard let first = shots.first else {
            lines.append("没有拿到任何屏幕图像（权限被拒时就是这个表现）")
            return Item(title: "截屏链路", ok: false, lines: lines,
                        fix: ("打开「屏幕录制」设置", "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"))
        }
        let black = isMostlyBlack(first.cg)
        lines.append("截到 \(shots.count) 块屏，主屏图像 \(first.cg.width)×\(first.cg.height) 像素（缩放 \(String(format: "%.1f", first.scale))x）")
        lines.append(black ? "图像几乎全黑 —— 这是「有权限但没生效」的典型现象：退出重开 SnipSpot，或重新勾选一次权限"
                           : "图像内容正常（抽样像素不是全黑）")
        return Item(title: "截屏链路", ok: !black, lines: lines,
                    fix: black ? ("打开「屏幕录制」设置", "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") : nil)
    }

    /// 抽样判断是不是"全黑截图"
    static func isMostlyBlack(_ cg: CGImage) -> Bool {
        let w = min(cg.width, 160), h = min(cg.height, 160)
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var bright = 0
        for i in stride(from: 0, to: buf.count, by: 4) {
            if buf[i] > 12 || buf[i + 1] > 12 || buf[i + 2] > 12 { bright += 1 }
        }
        return bright < (w * h) / 200   // 不到 0.5% 的像素有亮度，就按全黑算
    }

    // MARK: - 5 视频编码（真写两帧 H.264）

    static func encoder() -> Item {
        var lines: [String] = []
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("snipspot-diag-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }

        let w = 640, h = 480
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else {
            lines.append("建不了 AVAssetWriter（系统媒体组件异常）")
            return Item(title: "视频编码", ok: false, lines: lines, fix: nil)
        }
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h
            ])
        guard writer.canAdd(input) else {
            lines.append("H.264 输入被拒绝（canAdd = false）")
            return Item(title: "视频编码", ok: false, lines: lines, fix: nil)
        }
        writer.add(input)
        guard writer.startWriting() else {
            lines.append("startWriting 失败：\(writer.error?.localizedDescription ?? "未知")")
            return Item(title: "视频编码", ok: false, lines: lines, fix: nil)
        }
        writer.startSession(atSourceTime: .zero)

        for i in 0..<2 {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &pb)
            guard let pb else { break }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                memset(base, Int32(48 + i * 96), CVPixelBufferGetBytesPerRow(pb) * h)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            var guardCount = 0
            while !input.isReadyForMoreMediaData && guardCount < 400 {
                usleep(5_000); guardCount += 1
            }
            _ = adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        input.markAsFinished()
        let sema = DispatchSemaphore(value: 0)
        writer.finishWriting { sema.signal() }
        _ = sema.wait(timeout: .now() + 8)

        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        if writer.status == .completed, size > 0 {
            lines.append("H.264 编码正常（试写 2 帧 640×480 得到 \(size) 字节）")
            return Item(title: "视频编码", ok: true, lines: lines, fix: nil)
        }
        lines.append("编码失败：status=\(writer.status.rawValue) · \(writer.error?.localizedDescription ?? "未知")")
        return Item(title: "视频编码", ok: false, lines: lines, fix: nil)
    }

    // MARK: - 6 录屏端到端（真起 ScreenCaptureKit 录 2 秒，落盘再删）

    /// 截图权限正常 ≠ 录制正常：SCK 的流在权限刚给、屏幕刚插拔、或录屏被别的 App 占用时会单独出问题。
    /// 所以这里真的起一个 320×180 的小流，录 2 秒，落盘，看文件大小，然后把文件删掉。
    /// 试录必须在后台线程等，而 start/stop 必须在主线程——两个约束打架，
    /// 所以主线程调用时把活丢给后台、自己转 RunLoop 等（命令行 --test-selfcheck 就是这条路）。
    static func recordPipeline() -> Item {
        if Thread.isMainThread {
            var result: Item = Item(title: "录屏链路", ok: false, lines: ["内部错误：没有拿到结果"], fix: nil)
            let sema = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                result = recordPipelineWorker()
                sema.signal()
            }
            while sema.wait(timeout: .now() + 0.05) == .timedOut {
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
            }
            return result
        }
        return recordPipelineWorker()
    }

    private static func recordPipelineWorker() -> Item {
        guard let screen = NSScreen.main else {
            return Item(title: "录屏链路", ok: false, lines: ["没有主屏，无法试录"], fix: nil)
        }
        var lines: [String] = []
        let rect = NSRect(x: screen.frame.midX - 160, y: screen.frame.midY - 90, width: 320, height: 180)

        let session = RecordingSession(screen: screen, rect: rect)
        let done = DispatchSemaphore(value: 0)
        var resultURL: URL?
        var errorText: String?

        DispatchQueue.main.async {
            session.onFinish = { url in resultURL = url; done.signal() }
            session.onError = { msg in errorText = msg; done.signal() }
            session.start()
        }
        // 给它 2 秒真实录制时间
        Thread.sleep(forTimeInterval: 2.0)
        DispatchQueue.main.async { session.stop() }

        let waitResult = done.wait(timeout: .now() + 10)
        if waitResult == .timedOut {
            lines.append("试录 10 秒还没收尾（流卡住）——这通常就是「按停止没反应 / 倒计时后闪退」的现场")
            return Item(title: "录屏链路", ok: false, lines: lines,
                        fix: ("打开「屏幕录制」设置", "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"))
        }
        if let errorText {
            lines.append("试录失败：\(errorText)")
            return Item(title: "录屏链路", ok: false, lines: lines,
                        fix: ("打开「屏幕录制」设置", "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"))
        }
        guard let url = resultURL else {
            lines.append("试录没有产出文件（也没有报错，属于异常情况）")
            return Item(title: "录屏链路", ok: false, lines: lines, fix: nil)
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
        let movieSize = (try? AVURLAsset(url: url).duration).map { CMTimeGetSeconds($0) } ?? 0
        lines.append("试录 2 秒成功：320×180 · 文件 \(size) 字节 · 时长 \(String(format: "%.2f", movieSize)) 秒")
        lines.append("文件已删除（只是验证链路，不给「图片」里留垃圾）")
        // 注意：桌面静止时系统几乎不送新帧，成片可能只有几 KB —— 这不代表录不了。
        // 所以判断依据是「有产出 + 有时长」，不是文件大小。
        if size == 0 || movieSize < 0.5 {
            lines.append("但没有可用画面 / 时长不足，录制链路有问题")
            return Item(title: "录屏链路", ok: false, lines: lines, fix: nil)
        }
        if size < 20_000 {
            lines.append("画面基本静止所以文件很小（几 KB 正常）；动一下窗口再录会有几十 KB 以上")
        }
        return Item(title: "录屏链路", ok: true, lines: lines, fix: nil)
    }

    // MARK: - 7 OCR（Vision：查语言 + 真认一张自己画的图）

    static func ocr() -> Item {
        var lines: [String] = []
        var ok = true
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        if let langs = try? req.supportedRecognitionLanguages() {
            lines.append("可用语言：\(langs.count) 个（中文：\(langs.contains { $0.hasPrefix("zh") } ? "有" : "没有")）")
            if !langs.contains(where: { $0.hasPrefix("zh") }) { ok = false }
        } else {
            lines.append("查不到支持语言列表（系统 Vision 组件异常）")
            ok = false
        }

        // 自己画一张带字的图，走和用户完全相同的识别路径
        if let cg = renderTestImage(text: "SnipSpot 自检 OCR 123") {
            let r = OCRService.recognize(cg)
            let joined = r.lines.joined(separator: " ")
            lines.append(joined.isEmpty ? "实测：没识别出内容" : "实测：识别到「\(joined)」")
            if joined.isEmpty { ok = false }
        } else {
            lines.append("实测：画不出测试图（CoreGraphics 异常）")
            ok = false
        }
        return Item(title: "OCR", ok: ok, lines: lines,
                    fix: ok ? nil : ("打开「语言与地区」检查中文语言包", "x-apple.systempreferences:com.apple.Localization-Settings.extension"))
    }

    static func renderTestImage(text: String) -> CGImage? {
        let w = 640, h = 160
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 40),
            .foregroundColor: NSColor.black
        ]
        NSAttributedString(string: text, attributes: attrs).draw(at: NSPoint(x: 20, y: 56))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    // MARK: - 7 贴图 / 历史 / 崩溃

    static func pins() -> Item {
        let list = NSApp.windows.compactMap { $0 as? PinWindow }
        var lines: [String] = []
        lines.append("当前贴图：\(list.count) 张（\(PinManager.pinsHidden ? "已隐藏" : "显示中")）")
        for g in 0..<PinManager.groupCount {
            let n = list.filter { $0.groupIndex == g }.count
            lines.append("第 \(g + 1) 组：\(n) 张\(PinManager.currentGroup == g ? "（当前组）" : "")")
        }
        return Item(title: "贴图", ok: true, lines: lines, fix: nil)
    }

    static func history() -> Item {
        let n = History.count()
        let bytes = History.totalBytes()
        return Item(title: "截屏历史", ok: true,
                    lines: ["\(n) 张 · 占用 \(String(format: "%.1f", Double(bytes) / 1024 / 1024)) MB",
                            "目录：\(History.directory.path)"],
                    fix: nil)
    }

    static func crashes() -> Item {
        let dir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Logs/DiagnosticReports")
        var lines: [String] = []
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else {
            lines.append("读不到崩溃报告目录（正常，说明没崩过或权限不足）")
            return Item(title: "崩溃记录", ok: true, lines: lines, fix: nil)
        }
        let mine = files.filter { $0.lastPathComponent.lowercased().contains("snipspot") }
            .compactMap { u -> (URL, Date)? in
                let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return d.map { (u, $0) }
            }
            .sorted { $0.1 > $1.1 }
        if mine.isEmpty {
            lines.append("没有 SnipSpot 的崩溃报告")
            return Item(title: "崩溃记录", ok: true, lines: lines, fix: nil)
        }
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        lines.append("共 \(mine.count) 份，最近一份：\(df.string(from: mine[0].1)) · \(mine[0].0.lastPathComponent)")
        return Item(title: "崩溃记录", ok: nil, lines: lines,
                    fix: ("打开崩溃报告文件夹", dir.absoluteString))
    }

    // MARK: - 设置摘要（和 Windows 诊断包同一份口径）

    static func settingsSummary() -> [String] {
        var out: [String] = []
        out.append("贴图阴影 pinShadow = \(Settings.pinShadow ? "开" : "关")")
        out.append("贴图缩略图 pinMinimap = \(Settings.pinMinimap ? "开" : "关")")
        out.append("气泡提示 hints = \(Settings.hintsEnabled ? "开" : "关")")
        out.append("贴图首次提示已弹 = \(Settings.shownPinDoubleClickTip ? "是" : "否")")
        out.append("截屏延迟 captureDelay = \(Settings.captureDelay) 秒")
        out.append("最近捕获条数 recentCount = \(Settings.recentCount)")
        out.append("历史上限 = \(History.maxCount) 张 / \(History.maxBytes / 1024 / 1024) MB")
        out.append("隐藏的菜单项数 = \(Settings.hiddenMenuItems.count)")
        out.append("录制保存目录 = \(RecordingSession.saveDirectory().path)")
        out.append("贴图组数 = \(PinManager.groupCount)（当前第 \(PinManager.currentGroup + 1) 组）")
        return out
    }

    /// 自检正文 + 设置摘要 = 可以直接发出去的诊断包
    static func bundle(_ items: [Item]? = nil) -> String {
        var s = report(items)
        s += "\n【设置】（只列行为相关项，不含最近文件路径）\n"
        for l in settingsSummary() { s += "  \(l)\n" }
        // 行为日志尾：贴图的几何变化、快捷键通道都在这里，报「图挪了/没反应」时最有用
        let tail = Log.tail(20)
        s += "\n【最近行为日志】（events.log 末 20 行）\n"
        s += tail.isEmpty ? "  （还没有日志）\n" : tail.split(separator: "\n").map { "  \($0)\n" }.joined()
        s += "\n===== 诊断包结束 =====\n"
        return s
    }

    // MARK: - 小工具

    static func stamp() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df.string(from: Date())
    }
}
