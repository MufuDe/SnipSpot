import AppKit
import AVFoundation
import Carbon.HIToolbox

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// 排查"点了没反应"：菜单每次弹出都记一条
    func menuWillOpen(_ menu: NSMenu) {
        Log.write("托盘菜单已打开")
        refreshMenu()
    }

    static var strong: AppDelegate?

    static func shot(_ path: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", path]
        try? p.run(); p.waitUntilExit()
    }

    /// 菜单栏图标：与 App 图标同一母题（四个裁剪角 + 图钉），template 自动适配深浅色
    static func statusIcon() -> NSImage {
        // 与 App 图标同一套图形：四角裁剪框 + 正中间图钉（45°，针尖朝左下），template 渲染
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            let l: CGFloat = 2.0, r: CGFloat = 16.0, lo: CGFloat = 2.0, hi: CGFloat = 16.0
            let arm: CGFloat = 4.0
            for (cx, cy, sx, sy) in [(l, hi, 1.0, -1.0), (r, hi, -1.0, -1.0),
                                     (l, lo, 1.0, 1.0), (r, lo, -1.0, 1.0)] {
                path.move(to: NSPoint(x: cx + sx * arm, y: cy))
                path.line(to: NSPoint(x: cx, y: cy))
                path.line(to: NSPoint(x: cx, y: cy + sy * arm))
            }
            path.stroke()

            // 图钉：圆头 + 颈盘 + 针，整体 45° 指向左下
            let hx: CGFloat = 10.1, hy: CGFloat = 10.0
            NSBezierPath(ovalIn: NSRect(x: hx - 1.7, y: hy - 1.7, width: 3.4, height: 3.4)).fill()
            let collar = NSBezierPath()
            collar.lineWidth = 3.2
            collar.lineCapStyle = .round
            collar.move(to: NSPoint(x: hx - 0.2, y: hy - 0.5))
            collar.line(to: NSPoint(x: hx - 0.85, y: hy - 1.15))
            collar.stroke()
            let needle = NSBezierPath()
            needle.lineWidth = 1.3
            needle.lineCapStyle = .round
            needle.move(to: NSPoint(x: hx - 0.9, y: hy - 1.2))
            needle.line(to: NSPoint(x: 6.0, y: 5.9))
            needle.stroke()
            return true
        }
        img.isTemplate = true
        return img
    }

    private var statusItem: NSStatusItem!
    private var hotKeysEnabled = true
    private var menuRefs: [String: NSMenuItem] = [:]
    /// 菜单栏「贴图组」子菜单（每次打开菜单前重建，张数才是最新的）
    private let pinGroupMenu = NSMenu()
    private var recentMenu = NSMenu()
    /// 截屏历史面板（第一次打开时创建，之后复用）
    private var historyPanel: HistoryPanelController?
    private var delayMenu = NSMenu()
    private var autoPruneTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppUpdater.shared.autoCheckIfDue()
        // 托盘常驻：关掉最后一个窗口（比如贴图窗口）时不要被系统"自动终止"掉进程
        ProcessInfo.processInfo.disableAutomaticTermination("SnipSpot 需要常驻菜单栏")
        ProcessInfo.processInfo.disableSuddenTermination()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = AppDelegate.statusIcon()
            button.toolTip = "SnipSpot for macOS（F1 截屏 · F3 贴图）"
        }
        AppDelegate.strong = self
        AutoPrune.tick()   // 启动时按规则清一次（间隔没到就跳过）
        buildMenu()
        // 贴图增删 / 换组 / 移组后，菜单里的各组张数要跟着变
        NotificationCenter.default.addObserver(forName: .pinGroupsChanged, object: nil, queue: .main) { [weak self] _ in
            self?.refreshMenu()
        }
        NotificationCenter.default.addObserver(forName: SettingsWindowController.changed,
                                              object: nil, queue: .main) { [weak self] _ in
            self?.buildMenu()
        }
        registerHotKeys()
        Log.write("启动；快捷键通道=\(HotKeyCenter.shared.mode)；辅助功能=\(HotKeyCenter.accessibilityTrusted)；屏幕录制=\(ScreenCapturer.hasPermission())")
        if !HotKeyCenter.accessibilityTrusted {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { HotKeyCenter.promptAccessibility() }
        }

        if !CommandLine.arguments.contains(where: { $0.hasPrefix("--test") || $0 == "--demo-edit" }) {
            // 每 10 分钟醒一次，到点（默认 6 小时）才真跑，避免长时间开着不清理
            autoPruneTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
                AutoPrune.tick()
            }
        }

        if let i = CommandLine.arguments.firstIndex(of: "--quit-after"),
           i + 1 < CommandLine.arguments.count,
           let secs = Double(CommandLine.arguments[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + secs) { NSApp.terminate(nil) }
        }
        if CommandLine.arguments.contains("--dump-status") {
            let img = AppDelegate.statusIcon()
            let rep = NSImage(size: NSSize(width: 144, height: 144))
            rep.lockFocus()
            NSColor(srgbRed: 0.12, green: 0.13, blue: 0.18, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 144, height: 144).fill()
            img.draw(in: NSRect(x: 12, y: 12, width: 120, height: 120))
            rep.unlockFocus()
            if let tiff = rep.tiffRepresentation, let bmp = NSBitmapImageRep(data: tiff),
               let png = bmp.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "/tmp/status_icon.png"))
                print("写好了 /tmp/status_icon.png")
            }
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--stress") {
            var cycle = 0
            func step() {
                cycle += 1
                if cycle > 6 {
                    print("6 轮开关窗口演练完成，进程正常")
                    NSApp.terminate(nil)
                    return
                }
                CaptureController.shared.start(mode: .normal)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    CaptureController.shared.cancel()
                    let img = NSImage(size: NSSize(width: 120, height: 80))
                    PinManager.pin(image: img, at: NSPoint(x: 300, y: 400), screen: NSScreen.main!)
                    PinManager.pin(image: img, at: NSPoint(x: 500, y: 400), screen: NSScreen.main!)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        for w in PinWindow.all { w.close() }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { step() }
                    }
                }
            }
            step()
            return
        }
        if CommandLine.arguments.contains("--test-pin") {
            let img = NSImage(size: NSSize(width: 460, height: 140))
            img.lockFocus()
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 460, height: 140).fill()
            ("SnipSpot 贴图方向 ABC 123" as NSString).draw(
                at: NSPoint(x: 18, y: 52),
                withAttributes: [.font: NSFont.systemFont(ofSize: 26),
                                 .foregroundColor: NSColor.black])
            img.unlockFocus()
            PinManager.pin(image: img, at: NSPoint(x: 420, y: 520), screen: NSScreen.main!)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                print("5 秒：进程存活，贴图窗口 \(PinWindow.all.count) 个")
                for w in PinWindow.all { w.close() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                print("关掉全部贴图 3 秒后：仍在运行（未被系统自动终止）")
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-pinundo") {
            // 1.11.7 自检：贴图编辑回写 + 一层撤销，重点看「左上角不动」和尺寸跟图走
            func mk(_ w: CGFloat, _ h: CGFloat, _ hex: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: w, height: h))
                im.lockFocus()
                hex.setFill()
                NSRect(x: 0, y: 0, width: w, height: h).fill()
                im.unlockFocus()
                return im
            }
            let a = mk(300, 200, .systemBlue)
            let b = mk(420, 260, .systemGreen)   // 尺寸故意和 a 不同
            let origin = NSPoint(x: 400, y: 500)
            let pin = PinManager.pin(image: a, at: origin, screen: NSScreen.main!)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let f0 = pin.frame
                print("A 初始：origin=\(Int(f0.minX)),\(Int(f0.minY)) size=\(Int(f0.width))×\(Int(f0.height))")
                pin.setImage(b)
                let f1 = pin.frame
                print("B 回写后：origin=\(Int(f1.minX)),\(Int(f1.minY)) size=\(Int(f1.width))×\(Int(f1.height))"
                      + " · 左上角固定=\(f1.minX == f0.minX && f1.maxY == f0.maxY)"
                      + " · 尺寸跟随=\(f1.width == 420 && f1.height == 260)")
                print("A 可撤销=\(pin.canUndoEdit)")
                pin.undoEdit()
                let f2 = pin.frame
                print("C 撤销后：origin=\(Int(f2.minX)),\(Int(f2.minY)) size=\(Int(f2.width))×\(Int(f2.height))"
                      + " · 回到蓝色原图=\(f2.width == 300 && f2.height == 200 && f2.maxY == f0.maxY)")
                pin.undoEdit()   // 再按一次应该换回 B
                let f3 = pin.frame
                print("D 再撤销（换回）：size=\(Int(f3.width))×\(Int(f3.height)) · 是绿色那张=\(f3.width == 420)")
                for w in PinWindow.all { w.close() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSApp.terminate(nil) }
            }
            return
        }
        if CommandLine.arguments.contains("--test-editortip") {
            // 1.11.11 自检：截图编辑器里「空格收起」的两条语义
            // 没标注 → 不冻结，拖动等于重新框选；画过 → 冻结底图，标注留着，展开也不换回来
            CaptureController.shared.start(mode: .normal)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                guard let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first else {
                    print("没拿到 OverlayView")
                    NSApp.terminate(nil)
                    return
                }
                v.debugSelect(NSRect(x: 300, y: 260, width: 520, height: 380))
                print("A 未画标注：\(v.collapseMessage())")
                v.debugPressSpace()
                print("A 空格收起：toolbarHidden=\(v.debugToolbarHidden)"
                      + " · 底图冻结=\(v.debugFrozen)（无标注应为 false，拖动仍是实时框选）")
                v.debugPressSpace()
                print("B 再按空格展开：toolbarHidden=\(v.debugToolbarHidden)")

                v.debugAnnotate()
                print("C 画了 \(v.debugAnnCount) 笔：\(v.collapseMessage())")
                v.debugPressSpace()
                print("C 空格收起：toolbarHidden=\(v.debugToolbarHidden)"
                      + " · 底图冻结=\(v.debugFrozen)（应为 true）"
                      + " · 标注 \(v.debugAnnCount) 笔")
                v.debugPressSpace()
                print("D 再展开：toolbarHidden=\(v.debugToolbarHidden)"
                      + " · 底图仍冻结=\(v.debugFrozen)（展开不该换回屏幕新内容）"
                      + " · 标注仍 \(v.debugAnnCount) 笔")
                fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    CaptureController.shared.cancel()
                    NSApp.terminate(nil)
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-pincursor") {
            // 1.11.10 自检：把光标挪到贴图中央，外部用 `screencapture -C`（带光标）截图核对
            // 是不是「张开的手」。屏幕坐标原点和 NSScreen.frame 一致（左上为 0,0）。
            let img = NSImage(size: NSSize(width: 360, height: 240))
            img.lockFocus()
            NSColor.systemOrange.setFill()
            NSRect(x: 0, y: 0, width: 360, height: 240).fill()
            img.unlockFocus()
            let scr = NSScreen.main!
            let vf = scr.visibleFrame
            let origin = NSPoint(x: vf.midX - 180, y: vf.midY - 120)
            let pin = PinManager.pin(image: img, at: origin, screen: scr)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                pin.makeKeyAndOrderFront(nil)
                pin.makeFirstResponder(pin.contentView)
                let f = pin.frame
                let center = NSPoint(x: f.midX, y: f.midY)
                // AppKit 左下原点 → 屏幕左上原点
                let screenH = NSScreen.screens[0].frame.height
                CGAssociateMouseAndMouseCursorPosition(1)
                CGWarpMouseCursorPosition(CGPoint(x: center.x, y: screenH - center.y))
                print("贴图 frame=\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))×\(Int(f.height))")
                print("光标目标=\(Int(center.x)),\(Int(center.y))（AppKit 坐标）")
                fflush(stdout)

                // 光标真正生效要等系统派发一次鼠标移动，所以延后一问再读 NSCursor.current
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    let c = NSCursor.current
                    let name: String
                    if c === NSCursor.openHand { name = "openHand（张开的手，符合预期）" }
                    else if c === NSCursor.closedHand { name = "closedHand" }
                    else if c === NSCursor.arrow { name = "arrow（箭头，未生效）" }
                    else { name = "其它光标" }
                    print("A 悬停在贴图上：NSCursor.current = \(name)")

                    // 再核对「按住 → 握拳」这一段：等价的 push/pop 配对
                    NSCursor.closedHand.push()
                    print("B push closedHand 后：current = "
                          + "\(NSCursor.current === NSCursor.closedHand ? "closedHand（符合预期）" : "未生效")")
                    NSCursor.pop()
                    print("C pop 之后：current = "
                          + "\(NSCursor.current === NSCursor.closedHand ? "仍是 closedHand（异常）" : "已复原")")
                    fflush(stdout)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                for w in PinWindow.all { w.close() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
            }
            return
        }
        if CommandLine.arguments.contains("--test-pinkeep") {
            // 1.11.9 自检：贴图拖到所有屏幕外之后，应被拽回最近那块屏，留 40pt 可见
            let img = NSImage(size: NSSize(width: 300, height: 200))
            img.lockFocus()
            NSColor.systemTeal.setFill()
            NSRect(x: 0, y: 0, width: 300, height: 200).fill()
            img.unlockFocus()
            let scr = NSScreen.main!
            let vf = scr.visibleFrame
            let pin = PinManager.pin(image: img, at: NSPoint(x: vf.minX + 100, y: vf.minY + 100),
                                     screen: scr)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                print("A 正常位置：\(Int(pin.frame.minX)),\(Int(pin.frame.minY))"
                      + " · 与屏幕相交=\(pin.frame.intersects(vf))")

                // 拖到屏幕右侧很远处（模拟用户把它甩出屏外）。
                // 注意：程序化移动时鼠标键是松的，windowDidMove 会立刻纠正，
                // 所以这里打的是「请求落点 → 实际落点」，不是原样停在外面。
                let target = NSPoint(x: vf.maxX + 1200, y: vf.minY + 60)
                pin.setFrameOrigin(target)
                print("B 请求甩到 \(Int(target.x)),\(Int(target.y)) → 实际落在 "
                      + "\(Int(pin.frame.minX)),\(Int(pin.frame.minY))"
                      + " · 屏幕可视区右边界 \(Int(vf.maxX))"
                      + " · 与屏幕相交=\(pin.frame.intersects(vf))")

                pin.keepOnScreenIfNeeded()
                let f = pin.frame
                let vis = f.intersection(vf)
                print("C 拽回后：\(Int(f.minX)),\(Int(f.minY)) size \(Int(f.width))×\(Int(f.height))"
                      + " · 与屏幕相交=\(f.intersects(vf))"
                      + " · 可见宽 \(Int(vis.width))（应≈40）")

                // 屏内小挪一下不该被误拽
                let before = pin.frame.origin
                pin.setFrameOrigin(NSPoint(x: before.x - 30, y: before.y - 20))
                pin.keepOnScreenIfNeeded()
                print("D 屏内小挪：从 \(Int(before.x)),\(Int(before.y)) 到 "
                      + "\(Int(pin.frame.minX)),\(Int(pin.frame.minY)) · 未被误拽="
                      + "\((pin.frame.minX == before.x - 30 && pin.frame.minY == before.y - 20))")

                for w in PinWindow.all { w.close() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
            }
            return
        }
        if CommandLine.arguments.contains("--test-pingroups") {
            // 1.11.4 自检：贴图组子菜单的张数 / 勾选 / 置灰，以及「移到另一组」
            let mk = { (label: String) -> NSImage in
                let img = NSImage(size: NSSize(width: 260, height: 120))
                img.lockFocus()
                NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 260, height: 120).fill()
                label.draw(at: NSPoint(x: 14, y: 46),
                           withAttributes: [.font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor.black])
                img.unlockFocus()
                return img
            }
            let a = PinManager.pin(image: mk("A 第1组"), at: NSPoint(x: 120, y: 600), screen: NSScreen.main!)
            _ = PinManager.pin(image: mk("B 第1组"), at: NSPoint(x: 420, y: 600), screen: NSScreen.main!)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if let d = AppDelegate.strong {
                    print("【初始：第1组 2 张】")
                    d.debugDumpPinGroupMenu().forEach { print("  " + $0) }
                }
                print("第1组=\(PinManager.pinCount(inGroup: 0)) 张，第2组=\(PinManager.pinCount(inGroup: 1)) 张")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                let target = PinManager.moveToOtherGroup(a)
                print("把 A 移到第 \(target + 1) 组 → A 可见=\(a.isVisible)（应为 false）")
                if let d = AppDelegate.strong {
                    print("【移组后】")
                    d.debugDumpPinGroupMenu().forEach { print("  " + $0) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                _ = PinManager.switchTo(group: 1)
                print("切到第 2 组 → 可见贴图 \(PinWindow.all.filter { $0.isVisible }.count) 张（应为 1），"
                      + "A 可见=\(a.isVisible)")
                if let d = AppDelegate.strong {
                    print("【第 2 组为当前组】")
                    d.debugDumpPinGroupMenu().forEach { print("  " + $0) }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-pinmini") {
            // 1.11.3 自检：超大贴图的缩略图「悬停才出现」、缩放角标跟随
            let img = NSImage(size: NSSize(width: 620, height: 2400))
            img.lockFocus()
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 620, height: 2400).fill()
            for i in 0..<40 {
                ("第 \(i + 1) 行 内容 ABC") .draw(at: NSPoint(x: 20, y: CGFloat(2400 - 40 - i * 56)),
                                       withAttributes: [.font: NSFont.systemFont(ofSize: 20),
                                                        .foregroundColor: NSColor.darkGray])
            }
            img.unlockFocus()
            let pin = PinManager.pin(image: img, at: NSPoint(x: 300, y: 100), screen: NSScreen.main!)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                print("A 贴出后（未悬停）缩略图 frame: \(String(describing: pin.debugMinimapFrame))")
                print("A 显示比例: \(pin.displayPercent)%  窗口 \(pin.frame)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                pin.setHovering(true)
                print("B 悬停后 缩略图 frame: \(String(describing: pin.debugMinimapFrame))")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                pin.setHovering(false)
                print("C 移出后 缩略图 frame: \(String(describing: pin.debugMinimapFrame))")
                pin.debugZoom(1.4)
                print("D 缩放后 缩略图 frame: \(String(describing: pin.debugMinimapFrame)) 比例 \(pin.displayPercent)%")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                print("E 1.3 秒后（缩放脉冲已过、未悬停）缩略图 frame: \(String(describing: pin.debugMinimapFrame))")
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-selfcheck") {
            let items = Diagnostics.run()
            print(Diagnostics.bundle(items))
            print("—— 结构化摘要 ——")
            for it in items {
                print("\(it.title)|ok=\(it.ok.map { $0 ? "1" : "0" } ?? "-")|fix=\(it.fix?.title ?? "无")")
            }
            exit(0)
        }
        if CommandLine.arguments.contains("--test-selfcheck-window") {
            // 只用来本机核对窗口布局：把自检窗打开，5 秒后截图脚本自己去截
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                DiagnosticsWindowController.show()
            }
        }
        if CommandLine.arguments.contains("--test-export") {
            CaptureController.shared.start(mode: .normal)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                CaptureController.shared.debugExport()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--request-permissions") {
            ScreenCapturer.requestPermission()
            HotKeyCenter.promptAccessibility()
            Log.write("已请求屏幕录制 + 辅助功能权限")
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { NSApp.terminate(nil) }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-key"),
           i + 2 < CommandLine.arguments.count,
           let code = UInt16(CommandLine.arguments[i + 1]),
           let mods = UInt64(CommandLine.arguments[i + 2]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
                down?.flags = CGEventFlags(rawValue: mods)
                down?.post(tap: .cgSessionEventTap)
                let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
                up?.flags = CGEventFlags(rawValue: mods)
                up?.post(tap: .cgSessionEventTap)
                print("已模拟按键 keyCode=\(code) flags=\(mods)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { NSApp.terminate(nil) }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--menu-action"),
           i + 1 < CommandLine.arguments.count, let idx = Int(CommandLine.arguments[i + 1]) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                print("performActionForItem(at: \(idx)) → \(String(describing: self.statusItem.menu?.performActionForItem(at: idx)))")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 14) { NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--hover-recent") {
            // 真机验证：打开托盘菜单，用 AX 找到「最近捕获」那一行，把鼠标挪上去展开子菜单，再截图
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                self.statusItem.button?.performClick(nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                guard let pt = Self.findMenuItemPosition(title: "最近捕获") else {
                    print("没找到菜单项"); NSApp.terminate(nil); return
                }
                CGWarpMouseCursorPosition(CGPoint(x: pt.x, y: pt.y))
                print("鼠标挪到 \(pt)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
                if let cg = CGDisplayCreateImage(CGMainDisplayID()),
                   let d = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                    try? d.write(to: URL(fileURLWithPath: "/tmp/hover.png"))
                }
                print("已截图")
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--open-recent") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self.refreshRecentMenu()
                self.recentMenu.popUp(positioning: nil,
                                      at: NSPoint(x: 400, y: 300), in: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--open-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                print("performClick → \(String(describing: self.statusItem.button?.performClick(nil)))")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--test-autocopy") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                CaptureController.shared.start(mode: .autoCopy)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--test-quicksave") {
            CaptureController.shared.quickSave()
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                print("历史：\(History.count()) 张")
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-flow") {
            testFlow()
            return
        }
        if CommandLine.arguments.contains("--dump-menu") {
            dumpMenu()
            NSApp.terminate(nil)
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-scrollprobe"),
           i + 3 < CommandLine.arguments.count,
           let x = Double(CommandLine.arguments[i + 1]),
           let y = Double(CommandLine.arguments[i + 2]),
           let amt = Int32(CommandLine.arguments[i + 3]) {
            let pt = NSPoint(x: x, y: y)
            print("AX 可信=\(ScrollSession.accessibilityGranted)")
            CGWarpMouseCursorPosition(CGPoint(x: pt.x, y: pt.y))
            for _ in 0..<3 {
                if let up = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                    wheelCount: 1, wheel1: 4000, wheel2: 0, wheel3: 0) {
                    up.post(tap: .cghidEventTap)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            print("回到顶部后比例=\(String(describing: ScrollSession.scrollFraction(at: pt)))")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                CGWarpMouseCursorPosition(CGPoint(x: pt.x, y: pt.y))
                if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                    wheelCount: 1, wheel1: -amt, wheel2: 0, wheel3: 0) {
                    ev.post(tap: .cghidEventTap)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    print("滚 \(amt) px 后比例=\(String(describing: ScrollSession.scrollFraction(at: pt)))")
                    NSApp.terminate(nil)
                }
            }
            }
            return
        }

        if let i = CommandLine.arguments.firstIndex(of: "--test-scrollauto"),
           i + 4 < CommandLine.arguments.count,
           let x = Double(CommandLine.arguments[i + 1]),
           let y = Double(CommandLine.arguments[i + 2]),
           let w = Double(CommandLine.arguments[i + 3]),
           let h = Double(CommandLine.arguments[i + 4]) {
            let rect = NSRect(x: x, y: y, width: w, height: h)
            let session = ScrollSession(screen: NSScreen.main!, rect: rect)
            session.onImage = { img, _ in
                if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    print("自动滚动拼接结果=\(cg.width)x\(cg.height) px（选区高 \(Int(h * 2)) px）")
                    let rep = NSBitmapImageRep(cgImage: cg)
                    if let d = rep.representation(using: .png, properties: [:]) {
                        try? d.write(to: URL(fileURLWithPath: "/tmp/scrollauto.png"))
                    }
                }
                NSApp.terminate(nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { session.start() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 100) {
                print("超时未完成，手动结束"); session.finish()
            }
            return
        }
        if CommandLine.arguments.contains("--test-scrollreal") {
            // 真机集成测试：自己开一个可滚动的长文档窗口，自己滚动，验证抓帧+拼接
            let win = NSWindow(contentRect: NSRect(x: 200, y: 260, width: 700, height: 520),
                               styleMask: .borderless, backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.backgroundColor = .white
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 700, height: 520))
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = true
            scroll.backgroundColor = .white
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 520))
            var seed: UInt32 = 20251214
            func rnd() -> UInt32 { seed = seed &* 1103515245 &+ 12345; return seed >> 16 }
            let pool = ["屏幕", "抓帧", "拼接", "位移", "滚动", "选区", "遮罩", "标注", "贴图",
                        "历史", "快捷键", "权限", "渲染", "像素", "比例", "图层"]
            let big = NSMutableAttributedString()
            for i in 1...260 {
                var line = String(format: "%03d  ", i)
                for _ in 0..<14 { line += pool[Int(rnd()) % pool.count] + " " }
                big.append(NSAttributedString(string: line + "\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 15),
                    .foregroundColor: NSColor.black]))
            }
            tv.textStorage?.setAttributedString(big)
            tv.isEditable = false
            scroll.documentView = tv
            win.contentView = scroll
            win.level = .floating
            win.orderFrontRegardless()
            let f = win.frame
            let viewRect = NSRect(x: f.minX, y: NSScreen.main!.frame.height - f.maxY,
                                  width: f.width, height: f.height)
            let session = ScrollSession(screen: NSScreen.main!, rect: viewRect)
            let docH = tv.frame.height
            var offset: CGFloat = 0
            session.onImage = { img, _ in
                if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    print("真机滚动拼接=\(cg.width)x\(cg.height) px，窗口高 \(Int(viewRect.height * 2)) px，文档高 \(Int(docH * 2)) px")
                    let rep = NSBitmapImageRep(cgImage: cg)
                    if let d = rep.representation(using: .png, properties: [:]) {
                        try? d.write(to: URL(fileURLWithPath: "/tmp/scrollreal.png"))
                    }
                }
                win.close()
                NSApp.terminate(nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { session.start() }
            // 有辅助功能权限时让程序自己发滚轮（和真实用法一致），没有才由测试自己滚
            guard !ScrollSession.accessibilityGranted else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 55) { session.finish() }
                return
            }
            // 每 0.75s 往下滚 120pt，滚到底为止
            let t = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { _ in
                offset = min(offset + 120, max(0, docH - 520))
                scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
                scroll.reflectScrolledClipView(scroll.contentView)
                if ProcessInfo.processInfo.environment["SNIPSPOT_TRACE"] != nil {
                    NSLog("scroll offset=%\(offset) docH=\(docH) clip=\(scroll.contentView.bounds.origin.y)")
                }
            }
            RunLoop.main.add(t, forMode: .common)
            DispatchQueue.main.asyncAfter(deadline: .now() + 55) { t.invalidate(); session.finish() }
            return
        }
        if CommandLine.arguments.contains("--probe-ax") {
            let args = CommandLine.arguments
            let i = args.firstIndex(of: "--probe-ax") ?? 0
            let x = Double(args[safe: i + 1] ?? "") ?? 700
            let y = Double(args[safe: i + 2] ?? "") ?? 400
            let pt = CGPoint(x: x, y: y)
            print("AX 可信=\(AXIsProcessTrusted())  探测点=\(pt)")
            if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                for info in list {
                    guard let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                          let bx = b["X"], let by = b["Y"], let bw = b["Width"], let bh = b["Height"] else { continue }
                    let r = CGRect(x: bx, y: by, width: bw, height: bh)
                    guard r.contains(pt) else { continue }
                    let layer = info[kCGWindowLayer as String] as? Int ?? -999
                    let pid = info[kCGWindowOwnerPID as String] as? Int32 ?? -1
                    let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
                    let num = info[kCGWindowNumber as String] as? Int ?? -1
                    print("窗口 layer=\(layer) pid=\(pid) owner=\(owner) num=\(num) bounds=\(r)")
                    if layer == 0 {
                        let app = AXUIElementCreateApplication(pid)
                        AXUIElementSetMessagingTimeout(app, 0.6)
                        var winsRef: CFTypeRef?
                        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef)
                        let wins = winsRef as? [AXUIElement] ?? []
                        print("   AXWindows err=\(err.rawValue) 数量=\(wins.count) 本进程=\(pid == getpid())")
                        for w in wins {
                            var titleRef: CFTypeRef?
                            AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &titleRef)
                            var pRef: CFTypeRef?, sRef: CFTypeRef?
                            AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pRef)
                            AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sRef)
                            var wp = CGPoint.zero, ws = CGSize.zero
                            if let pRef { AXValueGetValue(pRef as! AXValue, .cgPoint, &wp) }
                            if let sRef { AXValueGetValue(sRef as! AXValue, .cgSize, &ws) }
                            print("     窗口 '\(titleRef as? String ?? "")' pos=\(wp) size=\(ws) 与CG差=(\(wp.x - bx),\(wp.y - by),\(ws.width - bw),\(ws.height - bh))")
                        }
                    }
                }
            }
            if let rows = HoverRegion.debugTree(at: pt, maxDepth: 4) {
                for r in rows { print("TREE \(r)") }
            }
            if let g = HoverRegion.detect(at: pt, limitTo: NSScreen.screens.first ?? NSScreen.main!) {
                print("HoverRegion => \(g)")
            } else {
                print("HoverRegion => nil")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--test-hover") {
            // 调试：开框选覆盖层，然后把光标挪到指定位置，看“悬停自动识别”框住了什么
            let args = CommandLine.arguments
            let i = args.firstIndex(of: "--test-hover") ?? 0
            let px = CGFloat(Double(args[safe: i + 1] ?? "") ?? 760)
            let py = CGFloat(Double(args[safe: i + 2] ?? "") ?? 300)
            CaptureController.shared.start(mode: .normal)
            for (i, delay) in [1.6, 2.4, 3.2].enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    // 光靠 warp 不会给 App 发 mouseMoved，这里手动补一个
                    let pt = CGPoint(x: px + CGFloat(i % 2) * 7, y: py)
                    CGWarpMouseCursorPosition(pt)
                    CGAssociateMouseAndMouseCursorPosition(1)
                    if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                        mouseCursorPosition: pt, mouseButton: .left) {
                        ev.post(tap: .cghidEventTap)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                // 模拟单击：验证“点一下就采用这块”
                let pt = CGPoint(x: px, y: py)
                CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                        mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                            mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--test-scrollsuggest") {
            CaptureController.shared.start(mode: .scroll, ignoringDelay: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                for w in NSApp.windows {
                    guard let v = w.contentView as? OverlayView else { continue }
                    v.debugSuggest(rect: NSRect(x: 430, y: 300, width: 520, height: 330))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { NSApp.terminate(nil) }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-editor") {
            let path = CommandLine.arguments[safe: i + 1] ?? "/tmp/ed_test.mp4"
            let url = URL(fileURLWithPath: path)
            VideoEditor.open(url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "/tmp/ed1.png"]
                try? p.run(); p.waitUntilExit()
                guard let ed = VideoEditor.debugFirst else { print("没有编辑器实例"); NSApp.terminate(nil); return }
                ed.debugSetTrim(0.5, 2.2)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let p2 = Process()
                    p2.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    p2.arguments = ["-x", "/tmp/ed2.png"]
                    try? p2.run(); p2.waitUntilExit()
                    ed.debugExportMP4(URL(fileURLWithPath: "/tmp/ed_out.mp4")) { err in
                        print("MP4 导出：\(err ?? "成功")")
                        ed.debugExportGIF(URL(fileURLWithPath: "/tmp/ed_out.gif")) { err2 in
                            print("GIF 导出：\(err2 ?? "成功")")
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-editor-layers") {
            let path = CommandLine.arguments[safe: i + 1] ?? "/tmp/ed_test.mp4"
            let url = URL(fileURLWithPath: path)
            VideoEditor.open(url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                guard let ed = VideoEditor.debugFirst else { print("没有编辑器实例"); NSApp.terminate(nil); return }
                ed.debugSetTrim(0.3, 3.0)
                ed.debugAddLayers([(.zoom, 0.6, 1.4), (.text, 0.4, 2.0), (.blur, 1.8, 1.0)])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    let p2 = Process()
                    p2.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    p2.arguments = ["-x", "/tmp/ed_layers.png"]
                    try? p2.run(); p2.waitUntilExit()
                    ed.debugExportMP4(URL(fileURLWithPath: "/tmp/ed_layers.mp4")) { err in
                        print("图层 MP4：\(err ?? "成功")")
                        ed.debugExportGIF(URL(fileURLWithPath: "/tmp/ed_layers.gif")) { err2 in
                            print("图层 GIF：\(err2 ?? "成功")")
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-editor-draw") {
            let path = CommandLine.arguments[safe: i + 1] ?? "/tmp/rec1.mp4"
            VideoEditor.open(URL(fileURLWithPath: path))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                guard let ed = VideoEditor.debugFirst else { NSApp.terminate(nil); return }
                ed.debugSetTrim(0.0, 3.0)
                ed.debugAddDrawLayers()
                let sim = ed.debugSimulateDraw(.ellipse, from: CGPoint(x: 0.2, y: 0.2), to: CGPoint(x: 0.6, y: 0.45))
                print("模拟拖拽画标注：图层数=\(sim.0) 起点=\(sim.1) 终点=\(sim.2)")
                for line in ed.debugLayerSummary() { print("  图层: " + line) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    Self.shot("/tmp/ed_draw.png")
                    ed.debugExportMP4(URL(fileURLWithPath: "/tmp/ed_draw.mp4")) { err in
                        print("标注 MP4：\(err ?? "成功")")
                        NSApp.terminate(nil)
                    }
                }
            }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-editor-speed") {
            let path = CommandLine.arguments[safe: i + 1] ?? "/tmp/ed_test.mp4"
            VideoEditor.open(URL(fileURLWithPath: path))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                guard let ed = VideoEditor.debugFirst else { NSApp.terminate(nil); return }
                ed.debugSetTrim(0.0, 3.0)
                ed.debugAddLayers([(.speed, 1.0, 1.0), (.freeze, 2.2, 1.5)])
                ed.debugExportMP4(URL(fileURLWithPath: "/tmp/ed_speed.mp4")) { err in
                    print("速度/冻结 MP4：\(err ?? "成功")")
                    NSApp.terminate(nil)
                }
            }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-copyvideo") {
            let path = CommandLine.arguments[safe: i + 1] ?? "/tmp/ed_test.mp4"
            VideoEditor.open(URL(fileURLWithPath: path))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                guard let ed = VideoEditor.debugFirst else { NSApp.terminate(nil); return }
                ed.debugSetTrim(0.2, 2.4)
                ed.debugAddLayers([(.text, 0.3, 1.5)])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    Self.shot("/tmp/copy_ui.png")
                    ed.debugCopyVideo { ok, info in
                        print("拷贝结果=\(ok)  文件=\(info)")
                        let pb = NSPasteboard.general
                        print("剪贴板类型=\(pb.types?.map { $0.rawValue } ?? [])")
                        if let urls = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [NSURL] {
                            print("剪贴板文件=\(urls.map { $0.path ?? "" })")
                        }
                        NSApp.terminate(nil)
                    }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-recscreen") {
            RecordingOverlay.beginScreen()
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
                print("整屏录制中=\(RecordingSession.current != nil)")
                RecordingSession.current?.stop()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { NSApp.terminate(nil) }
            }
            return
        }
        if CommandLine.arguments.contains("--test-countdown") {
            let rect = NSRect(x: 300, y: 300, width: 700, height: 400)
            RecordCountdown.show(rect: rect, seconds: 5) {
                print("倒计时结束，应当开始录制")
                NSApp.terminate(nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "/tmp/cd1.png"]
                try? p.run(); p.waitUntilExit()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
            }
            return
        }
        if CommandLine.arguments.contains("--test-recpause") {
            let rect = NSRect(x: 300, y: 300, width: 480, height: 300)
            guard let screen = NSScreen.main else { NSApp.terminate(nil); return }
            let session = RecordingSession(screen: screen, rect: rect)
            RecordingSession.current = session
            session.onFinish = { url in
                let asset = AVURLAsset(url: url)
                print("暂停测试成片时长 \(String(format: "%.2f", CMTimeGetSeconds(asset.duration))) 秒（实际录 3+3=6，暂停 3 秒不算）")
                NSApp.terminate(nil)
            }
            session.onError = { m in print("失败：\(m)"); NSApp.terminate(nil) }
            session.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { session.pause(); print("暂停") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { session.resume(); print("继续") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 9.0) { session.stop() }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-recflow") {
            let a = CommandLine.arguments
            let x = Double(a[safe: i + 1] ?? "") ?? 300
            let y = Double(a[safe: i + 2] ?? "") ?? 260
            let w = Double(a[safe: i + 3] ?? "") ?? 700
            let h = Double(a[safe: i + 4] ?? "") ?? 400
            func post(_ type: CGEventType, _ p: CGPoint) {
                if let e = CGEvent(mouseEventSource: nil, mouseType: type,
                                   mouseCursorPosition: p, mouseButton: .left) {
                    e.post(tap: .cghidEventTap)
                }
            }
            func snap(_ path: String, then: @escaping () -> Void) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", path]
                try? p.run(); p.waitUntilExit()
                then()
            }
            RecordingOverlay.beginRegion()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                post(.mouseMoved, CGPoint(x: x, y: y))
                usleep(120_000)
                post(.leftMouseDown, CGPoint(x: x, y: y))
                for i in 1...16 {
                    post(.leftMouseDragged, CGPoint(x: x + w * Double(i) / 16,
                                                    y: y + h * Double(i) / 16))
                    usleep(28_000)
                }
                post(.leftMouseUp, CGPoint(x: x + w, y: y + h))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                snap("/tmp/rc1.png") {
                    // 点「开始录制」：按钮在选区下沿 10pt 处，高 34
                    let barY = y + h + 27
                    post(.mouseMoved, CGPoint(x: x + w / 2, y: barY))
                    usleep(120_000)
                    post(.leftMouseDown, CGPoint(x: x + w / 2, y: barY))
                    usleep(60_000)
                    post(.leftMouseUp, CGPoint(x: x + w / 2, y: barY))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                        snap("/tmp/rc2.png") {
                            print("录制中=\(RecordingSession.current != nil)")
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                RecordingSession.current?.stop()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                                let p = Process()
                                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                                p.arguments = ["-x", "/tmp/edflow.png"]
                                try? p.run(); p.waitUntilExit()
                                print("录完自动开编辑器=\(VideoEditor.debugFirst != nil)")
                                NSApp.terminate(nil)
                            }
                            }
                        }
                    }
                }
            }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-record") {
            let secs = Double(CommandLine.arguments[safe: i + 1] ?? "") ?? 4
            let rect = NSRect(x: 300, y: 300, width: 640, height: 360)
            guard let screen = NSScreen.main else { NSApp.terminate(nil); return }
            let session = RecordingSession(screen: screen, rect: rect)
            RecordingSession.current = session
            session.onFinish = { url in
                print("录制完成：\(url.path)")
                let asset = AVURLAsset(url: url)
                print("时长 \(String(format: "%.2f", CMTimeGetSeconds(asset.duration))) 秒")
                NSApp.terminate(nil)
            }
            session.onError = { msg in
                print("录制失败：\(msg)")
                NSApp.terminate(nil)
            }
            session.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + secs) { session.stop() }
            return
        }
        if CommandLine.arguments.contains("--test-recsel") {
            RecordingOverlay.beginRegion()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "/tmp/rs1.png"]
                try? p.run(); p.waitUntilExit()
                RecordingOverlay.cleanup()
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-ocrflow") {
            // 真鼠标链路：进入 OCR 框选 → 拖一个矩形 → 松手 → 应弹结果面板
            CaptureController.shared.start(mode: .ocr, ignoringDelay: true)
            let a = CommandLine.arguments
            let idx = a.firstIndex(of: "--test-ocrflow") ?? 0
            let x = Double(a[safe: idx + 1] ?? "") ?? 260
            let y = Double(a[safe: idx + 2] ?? "") ?? 320
            let w = Double(a[safe: idx + 3] ?? "") ?? 760
            let hh = Double(a[safe: idx + 4] ?? "") ?? 320
            func post(_ type: CGEventType, _ p: CGPoint) {
                if let e = CGEvent(mouseEventSource: nil, mouseType: type,
                                   mouseCursorPosition: p, mouseButton: .left) {
                    e.post(tap: .cghidEventTap)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
                let p0 = CGPoint(x: x, y: y)
                post(.mouseMoved, p0)
                usleep(150_000)
                post(.leftMouseDown, p0)
                let steps = 16
                for i in 1...steps {
                    let p = CGPoint(x: x + w * Double(i) / Double(steps),
                                    y: y + hh * Double(i) / Double(steps))
                    usleep(30_000)
                    post(.leftMouseDragged, p)
                }
                usleep(120_000)
                post(.leftMouseUp, CGPoint(x: x + w, y: y + hh))
                print("已模拟拖选：\(x),\(y) \(w)x\(hh)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "/tmp/of1.png"]
                try? p.run(); p.waitUntilExit()
                print("面板是否在屏幕上=\(OCRResultPanel.isShowing)")
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-scrollselect") {
            CaptureController.shared.start(mode: .scroll, ignoringDelay: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                for w in NSApp.windows {
                    guard let v = w.contentView as? OverlayView else { continue }
                    v.debugScrollSelect(NSRect(x: 400, y: 260, width: 600, height: 400))
                    v.debugStartCountdown()
                    print("滚动框选完成：选区=\(v.selRect)，开始倒计时（延时设置=\(Settings.captureDelay) 秒）")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        print("2 秒时，滚动会话已存在=\(ScrollSession.current != nil)（应为 false）")
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                        print("4 秒时，滚动会话已存在=\(ScrollSession.current != nil)（延时 5 秒时应为 false）")
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6.5) {
                        print("6.5 秒时，滚动会话已存在=\(ScrollSession.current != nil)（应为 true）")
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--test-scrollrunning") {
            CaptureController.shared.start(mode: .scroll)
            let rect = NSRect(x: 400, y: 260, width: 600, height: 400)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                for w in NSApp.windows {
                    guard let v = w.contentView as? OverlayView else { continue }
                    v.debugScrollRunning(rect)
                    w.ignoresMouseEvents = true
                }
                let hud = ScrollHUDWindow(text: "滚动捕获中：正在自动滚动，按 Esc 或点“完成”结束")
                hud.onFinish = { NSApp.terminate(nil) }
                hud.show(on: NSScreen.main!, avoiding: rect)
                print("滚动进行中态已展示")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 14) { NSApp.terminate(nil) }
            return
        }
        if CommandLine.arguments.contains("--test-zoom") {
            let w = 900, h = 3600
            let img = NSImage(size: NSSize(width: CGFloat(w) / 2, height: CGFloat(h) / 2))
            img.lockFocus()
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: CGFloat(w) / 2, height: CGFloat(h) / 2).fill()
            for i in 0..<30 {
                ("缩放测试第 \(i + 1) 行 · ABC 0123456789" as NSString).draw(
                    at: NSPoint(x: 20, y: CGFloat(h) / 2 - 40 - CGFloat(i) * 56),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 24),
                                     .foregroundColor: NSColor.black])
            }
            img.unlockFocus()
            func snap(_ path: String) {
                if let cg = CGDisplayCreateImage(CGMainDisplayID()),
                   let d = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                    try? d.write(to: URL(fileURLWithPath: path))
                    print("已截图 \(path) \(cg.width)x\(cg.height)")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                CaptureController.shared.editImage(img, on: NSScreen.main!)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                guard let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first else {
                    print("编辑器没打开"); NSApp.terminate(nil); return
                }
                let before = v.debugImageRect
                let anchor = NSPoint(x: before.midX, y: before.minY + before.height * 0.2)
                v.debugZoom(3.0, at: anchor)
                print("编辑器 imageRect \(before) → \(v.debugImageRect)")
                print("缩放锚点 \(anchor) 缩略图可见=\(v.debugMinimapVisible) panel=\(v.debugMinimap.0)")
                // 锚点那一块应该还在原地：比较锚点相对图的位置
                print("锚点处图像比例 x=\((anchor.x - v.debugImageRect.minX) / v.debugImageRect.width) y=\((anchor.y - v.debugImageRect.minY) / v.debugImageRect.height)")
                print("缩放前比例 x=\((anchor.x - before.minX) / before.width) y=\((anchor.y - before.minY) / before.height)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                snap("/tmp/zoom_editor.png")
                for win in NSApp.windows where win.contentView is OverlayView { win.orderOut(nil); win.close() }
                let screen = NSScreen.main!
                PinManager.pin(image: img,
                               at: NSPoint(x: screen.frame.midX - 120, y: screen.frame.minY + 160),
                               screen: screen)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.4) {
                guard let pin = PinWindow.all.last else { print("贴图没出来"); NSApp.terminate(nil); return }
                let before = pin.frame
                pin.debugZoom(1.8)
                pin.debugZoom(1.8)
                print("贴图 frame \(before) → \(pin.frame)")
                print("贴图缩略图=\(String(describing: pin.debugMinimapFrame))")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) {
                snap("/tmp/zoom_pin.png")
                NSApp.terminate(nil)
            }
            return
        }

        if CommandLine.arguments.contains("--test-imageeditor") {
            let w = 900, h = 2600
            let img = NSImage(size: NSSize(width: CGFloat(w) / 2, height: CGFloat(h) / 2))
            img.lockFocus()
            let g = NSGradient(colors: [NSColor(srgbRed: 0.98, green: 0.97, blue: 0.94, alpha: 1),
                                        NSColor(srgbRed: 0.9, green: 0.94, blue: 0.99, alpha: 1)])!
            g.draw(in: NSRect(x: 0, y: 0, width: CGFloat(w) / 2, height: CGFloat(h) / 2), angle: -90)
            for i in 0..<26 {
                ("第 \(i + 1) 行：滚动捕获拼接测试 ABC 0123456789" as NSString).draw(
                    at: NSPoint(x: 20, y: CGFloat(h) / 2 - 40 - CGFloat(i) * 48),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 22),
                                     .foregroundColor: NSColor.black.withAlphaComponent(0.8)])
            }
            img.unlockFocus()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                CaptureController.shared.editImage(img, on: NSScreen.main!)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                guard let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first else {
                    print("编辑器没打开"); NSApp.terminate(nil); return
                }
                print("长图编辑器：选区=\(v.selRect) 像素=\(v.debugPixelText)")
                if let out = v.renderResult(),
                   let cg = out.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    print("整图导出=\(cg.width)x\(cg.height)（原图应 900x2600）")
                    let rep = NSBitmapImageRep(cgImage: cg)
                    if let d = rep.representation(using: .png, properties: [:]) {
                        try? d.write(to: URL(fileURLWithPath: "/tmp/scroll-editor.png"))
                    }
                }
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-scrollfix") {
            let w = 300, h = 500
            var rows = [[UInt8]]()
            var seed: UInt32 = 12345
            func next() -> UInt8 {
                seed = seed &* 1103515245 &+ 12345
                return UInt8((seed >> 16) & 0xFF)
            }
            for _ in 0..<(h + 60) {
                var row = [UInt8]()
                for x in 0..<w { row.append(x % 7 == 0 ? next() : next() & 0b11110000) }
                rows.append(row)
            }
            var prev = [UInt8](), cur = [UInt8]()
            for y in 0..<h { prev.append(contentsOf: rows[y]) }
            for y in 0..<h { cur.append(contentsOf: rows[y + 37]) }
            let d = ScrollSession.estimateShift(prev: prev, cur: cur, width: w, height: h)
            print("合成的滚动位移应为 37，检测结果=\(String(describing: d))")
            let same = ScrollSession.estimateShift(prev: prev, cur: prev, width: w, height: h)
            print("两帧完全一样时结果=\(String(describing: same))（应为 nil）")
            // 真实场景：白底黑字的文档页，大片留白 + 少量文字行
            let tw = 600, th = 700
            var doc = [UInt8](repeating: 255, count: tw * th * 2)
            for line in stride(from: 0, to: th * 2, by: 24) {
                guard line + 12 < th * 2 else { break }
                for y in line..<(line + 12) {
                    for x in 60..<(tw - 60) where (x + y) % 11 < 7 {
                        doc[y * tw + x] = UInt8(40 + (x * 7 + y * 3) % 90)
                    }
                }
            }
            for expect in [23, 61, 300, 640] {
                let p2 = Array(doc[0..<(tw * th)])
                let c2 = Array(doc[(expect * tw)..<((expect + th) * tw)])
                let got = ScrollSession.estimateShift(prev: p2, cur: c2, width: tw, height: th)
                print("白底文档页位移应为 \(expect)，检测结果=\(String(describing: got))")
            }
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-scrollhud") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let s = ScrollSession(screen: NSScreen.main!, rect: NSRect(x: 200, y: 200, width: 400, height: 300))
                s.start()
                print("滚动会话已启动；HUD 存在=\(NSApp.windows.contains { $0 is ScrollHUDWindow })")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    s.cancel()
                    print("取消后会话已清理=\(ScrollSession.current == nil)")
                    NSApp.terminate(nil)
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-lastregion") {
            Settings.saveLastRegion(NSRect(x: 300, y: 300, width: 400, height: 250))
            print("已存上次区域=\(String(describing: Settings.lastRegionRect))")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                CaptureController.shared.captureLastRegion()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                if let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first {
                    print("覆盖层选区=\(v.selRect) 模式=\(v.mode)")
                    let f = v.shot.screen.frame
                    let back = NSRect(x: f.minX + v.selRect.minX, y: f.maxY - v.selRect.maxY,
                                      width: v.selRect.width, height: v.selRect.height)
                    print("换算回屏幕坐标=\(back)（应等于 300,300,400,250）")
                } else { print("没有覆盖层") }
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-delay") {
            Settings.captureDelay = 3
            let t0 = Date()
            print("设置延时 3 秒，开始计时")
            CaptureController.shared.start(mode: .normal)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                print("0.5 秒时是否已出现覆盖层=\(NSApp.windows.contains { $0.contentView is OverlayView })（应为 false）")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.5) {
                let has = NSApp.windows.contains { $0.contentView is OverlayView }
                print("5.5 秒时是否已出现覆盖层=\(has)（应为 true），耗时 \(String(format: "%.1f", Date().timeIntervalSince(t0))) 秒")
                CaptureController.shared.cancel()
                Settings.captureDelay = 0
                NSApp.terminate(nil)
            }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-ocrpanel") {
            let path = CommandLine.arguments[safe: i + 1] ?? "/tmp/ocr2.png"
            guard let img = NSImage(contentsOfFile: path),
                  let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                print("读不到图片：\(path)"); NSApp.terminate(nil); return
            }
            let r = OCRService.recognize(cg)
            OCRResultPanel.show(r)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "/tmp/op1.png"]
                try? p.run(); p.waitUntilExit()
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-qr") {
            let text = "https://github.com/MufuDe/SnipSpot"
            let f = CIFilter(name: "CIQRCodeGenerator")!
            f.setValue(text.data(using: .utf8), forKey: "inputMessage")
            f.setValue("H", forKey: "inputCorrectionLevel")
            let ci = f.outputImage!.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
            let ctx = CIContext()
            if let cg = ctx.createCGImage(ci, from: ci.extent) {
                let r = OCRService.recognize(cg)
                print("二维码测试 \(cg.width)x\(cg.height)")
                print("摘要：\(r.summary)")
                print("codes=\(r.codes)  kinds=\(r.codeKinds)")
                print("文字行数=\(r.lines.count)")
                try? ctx.writePNGRepresentation(of: ci, to: URL(fileURLWithPath: "/tmp/qr1.png"), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            }
            NSApp.terminate(nil)
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-ocr") {
            let path = CommandLine.arguments[safe: i + 1] ?? "/tmp/plain.png"
            guard let img = NSImage(contentsOfFile: path),
                  let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                print("读不到图片：\(path)"); NSApp.terminate(nil); return
            }
            print("识别 \(path)  \(cg.width)x\(cg.height)")
            let r = OCRService.recognize(cg)
            print("摘要：\(r.summary)")
            print("---- 文字 ----")
            print(r.text)
            if !r.codes.isEmpty {
                print("---- 码 ----")
                for (k, c) in zip(r.codeKinds, r.codes) { print("\(k): \(c)") }
            }
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-sizeopen") {
            CaptureController.shared.startDemo(editMode: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first else {
                    NSApp.terminate(nil); return
                }
                v.debugOpenSizeEditor(CommandLine.arguments.contains("right"))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 9) { NSApp.terminate(nil) }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--test-size") {
            let spec = CommandLine.arguments[safe: i + 1] ?? "800 × 600"
            CaptureController.shared.startDemo(editMode: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first else {
                    print("没有覆盖层"); NSApp.terminate(nil); return
                }
                print("初始：\(v.debugPixelText)")
                v.debugSize(spec)
                print("输入 \(spec) → \(v.debugPixelText)  sel=\(v.selRect)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { NSApp.terminate(nil) }
            }
            return
        }
        if CommandLine.arguments.contains("--test-ratio") {
            CaptureController.shared.startDemo(editMode: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first else {
                    print("没有覆盖层"); NSApp.terminate(nil); return
                }
                print("初始：\(v.debugPixelText)  sel=\(v.selRect)")
                let (chip, button) = v.debugChipFrames()
                print("尺寸标签=\(chip) 比例按钮=\(button)")
                v.debugRatio("正方形")
                print("正方形：\(v.debugPixelText)  sel=\(v.selRect)")
                v.debugRatio("9:16")
                print("9:16：\(v.debugPixelText)  sel=\(v.selRect)")
                v.debugRatio("2:3")
                print("2:3：\(v.debugPixelText)  sel=\(v.selRect)")
                v.debugSize("800 × 600")
                print("手输 800×600：\(v.debugPixelText)  sel=\(v.selRect)")
                v.debugRatio("自由格式")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { NSApp.terminate(nil) }
            }
            return
        }
        if CommandLine.arguments.contains("--test-pinedit") {
            let img = NSImage(size: NSSize(width: 300, height: 200))
            img.lockFocus()
            NSColor.systemTeal.setFill()
            NSRect(x: 0, y: 0, width: 300, height: 200).fill()
            ("贴图编辑 ABC" as NSString).draw(at: NSPoint(x: 20, y: 80),
                                              withAttributes: [.font: NSFont.systemFont(ofSize: 26),
                                                               .foregroundColor: NSColor.white])
            img.unlockFocus()
            PinManager.pin(image: img, at: NSPoint(x: 500, y: 400), screen: NSScreen.main!)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let pin = PinWindow.all.first else { print("没有贴图"); NSApp.terminate(nil); return }
                print("贴图 frame=\(pin.frame)")
                CaptureController.shared.editPin(pin)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                guard let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView })
                    .first(where: { $0.editTarget != nil }) else {
                    print("没有进入贴图编辑"); NSApp.terminate(nil); return
                }
                print("进入编辑：sel=\(v.selRect) 像素=\(v.debugPixelText) mode=\(v.mode)")
                v.debugRatio("正方形")
                print("正方形后 sel=\(v.selRect) 像素=\(v.debugPixelText)")
                v.debugSize("\(Int(v.selRect.width * 2)) × \(Int(v.selRect.height * 2))")
                print("手输后 sel=\(v.selRect) 像素=\(v.debugPixelText)")
                v.debugPin()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if let pin = PinWindow.all.first,
                       let cg = pin.image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                        print("贴图新内容=\(cg.width)x\(cg.height) px，窗口=\(pin.frame)")
                    }
                    print("进程存活")
                    NSApp.terminate(nil)
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-ocrretry") {
            let fake = OCRResult(lines: ["第一行", "第二行"], codes: [], codeKinds: [])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                OCRResultPanel.show(fake)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                print("面板显示中=\(OCRResultPanel.isShowing)")
                guard let p = NSApp.windows.compactMap({ $0 as? OCRResultPanel }).first else {
                    print("没找到 OCRResultPanel"); fflush(stdout); exit(1)
                }
                print("面板 frame=\(Int(p.frame.minX)),\(Int(p.frame.minY)) \(Int(p.frame.width))x\(Int(p.frame.height))")
                p.testRetry()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                let overlays = NSApp.windows.filter { $0.contentView is OverlayView }
                print("重选后面板还在=\(OCRResultPanel.isShowing)（应为 false）")
                print("重选后覆盖层数=\(overlays.count)（应为 1）")
                if let ol = overlays.first {
                    print("覆盖层可见=\(ol.isVisible)，尺寸=\(Int(ol.frame.width))x\(Int(ol.frame.height))")
                }
                fflush(stdout); exit(0)
            }
            return
        }
        if CommandLine.arguments.contains("--test-ocrjoin") {
            let samples: [(String, [String])] = [
                ("中文整段", ["这是第一行文字，", "接着是第二行文字。", "第三行也是中文"]),
                ("英文整段", ["Hello world", "this is a test", "of joining lines"]),
                ("中英混排", ["SnipSpot 是一个", "macOS 上的截图工具"]),
                ("空行分段", ["第一段第一行", "第一段第二行", "", "第二段第一行"]),
                ("单行", ["只有一行"]),
                ("句末断段", ["这是第一段。", "这是第二段。", "第三段没有句号"]),
                ("冒号续接", ["清单如下：", "第一项", "第二项"]),
                ("列表项", ["安装步骤：", "1. 下载 dmg", "2. 拖进 Applications", "（3）完成"]),
                ("引号收尾", ["他说「走吧。」", "然后我们出发了。"]),
                ("英文断段", ["This is one.", "This is two.", "and continues"])
            ]
            for (name, lines) in samples {
                print("== \(name) ==")
                print("保留换行：\(OCRText.join(lines, keepLineBreaks: true).replacingOccurrences(of: "\n", with: "⏎"))")
                print("合并成段：\(OCRText.join(lines, keepLineBreaks: false).replacingOccurrences(of: "\n", with: "⏎"))")
            }
            fflush(stdout); exit(0)
        }
        if CommandLine.arguments.contains("--test-quadpreset") {
            CaptureController.shared.start(mode: .perspective, ignoringDelay: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                guard let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first else {
                    print("没有 OverlayView"); fflush(stdout); exit(1)
                }
                func showPoints(_ tag: String) {
                    let pts = v.testQuadPoints().map { String(format: "(%.0f,%.0f)", $0.x, $0.y) }
                        .joined(separator: " ")
                    print("\(tag)：四点 " + pts)
                }
                print("A 无悬停区域：候选 " + v.testQuadPresets()
                        .map { "\($0.0) " + String(format: "(%.0f,%.0f,%.0fx%.0f)",
                            $0.1.minX, $0.1.minY, $0.1.width, $0.1.height) }.joined(separator: " | "))
                showPoints("A ")

                v.testSetHoverRect(NSRect(x: 200, y: 150, width: 600, height: 400))
                print("B 设悬停区域 (200,150,600x400)：候选 " + v.testQuadPresets()
                        .map { $0.0 }.joined(separator: " → "))
                v.testCycleQuadPreset(1)
                showPoints("C 空格一次")

                v.testNudgeFirstPoint(dx: 30, dy: 20)
                showPoints("D 左上微调 +30,+20 ")
                v.testCycleQuadPreset(1)
                showPoints("E 再空格一次")
                fflush(stdout)
                exit(0)
            }
            return
        }

        if let qi = CommandLine.arguments.firstIndex(of: "--test-quad") {
            var pts: [NSPoint] = []
            var i = qi + 1
            while i + 1 < CommandLine.arguments.count,
                  let x = Double(CommandLine.arguments[i]),
                  let y = Double(CommandLine.arguments[i + 1]) {
                pts.append(NSPoint(x: x, y: y)); i += 2
            }
            let autoCommit = CommandLine.arguments.contains("--test-quadcommit")
            var wantSize: (Int, Int)?
            if let si = CommandLine.arguments.firstIndex(of: "--test-quadsize"),
               si + 2 < CommandLine.arguments.count,
               let w = Int(CommandLine.arguments[si + 1]),
               let h = Int(CommandLine.arguments[si + 2]) {
                wantSize = (w, h)
            }
            CaptureController.shared.start(mode: .perspective, ignoringDelay: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                for w in NSApp.windows {
                    guard let v = w.contentView as? OverlayView else { continue }
                    if pts.count == 4 {
                        v.quadPreset = pts
                        // 重新开一次，让预设点生效
                        v.testRestartQuad()
                    }
                    if let s = wantSize { v.testSetQuadSize(CGSize(width: s.0, height: s.1)) }
                }
            }
            if autoCommit {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    for w in NSApp.windows {
                        (w.contentView as? OverlayView)?.testCommitQuad()
                    }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-pinoriginal") {
            // 1.11.22 自检：右键「贴回原图」贴出来的应是没标注的画面，且落成一条新历史
            func sample(_ im: NSImage?) -> String {
                guard let im,
                      let cg = im.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let c = NSBitmapImageRep(cgImage: cg).colorAt(x: 60, y: 40) else { return "读取失败" }
                return String(format: "r=%.2f g=%.2f b=%.2f", c.redComponent, c.greenComponent, c.blueComponent)
            }
            let img = NSImage(size: NSSize(width: 200, height: 140))
            img.lockFocus(); NSColor.systemTeal.setFill()
            NSRect(x: 0, y: 0, width: 200, height: 140).fill(); img.unlockFocus()
            guard let url = History.add(img) else { print("历史写入失败"); NSApp.terminate(nil); return }
            let key = url.lastPathComponent
            let historyBefore = History.count()
            PinManager.pin(image: img, at: NSPoint(x: 460, y: 560), screen: NSScreen.main!, history: url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let pin = PinWindow.all.last else { print("没贴出来"); NSApp.terminate(nil); return }
                let red = NSImage(size: NSSize(width: 200, height: 140))
                red.lockFocus(); NSColor.systemRed.setFill()
                NSRect(x: 0, y: 0, width: 200, height: 140).fill(); red.unlockFocus()
                pin.setImage(red, reason: "自检标注")
                print("标注后当前贴图像素：\(sample(pin.image))")
                pin.close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let item = NSMenuItem(title: "贴回原图", action: nil, keyEquivalent: "")
                    item.representedObject = url
                    self.pinOriginalBackup(item)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        if let p = PinWindow.all.last {
                            print("贴回原图像素：\(sample(p.image))（应为青绿 teal）")
                        } else { print("没贴出原图") }
                        print("历史条数：\(historyBefore) → \(History.count())")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            let newest = History.files().first?.lastPathComponent ?? "无"
                            print("新历史首条=\(newest)（与原来 \(key) 不同即正确）")
                            for w in PinWindow.all { w.close() }
                            try? FileManager.default.removeItem(at: url)
                            try? FileManager.default.removeItem(
                                at: History.originalsDirectory.appendingPathComponent(key))
                            if let n = History.files().first, n.lastPathComponent != key {
                                try? FileManager.default.removeItem(at: n)
                                PinRecords.remove(n.lastPathComponent)
                            }
                            PinRecords.remove(key)
                            print("结束")
                            fflush(stdout)
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--show-histpanel") {
            // 只为截图核对布局：开面板，12 秒后自己退出
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.openHistoryPanel()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
                print("面板已开"); fflush(stdout); NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-histmem") {
            // 1.11.27 自检：筛选/搜索词会被记住；面板改动会通知托盘刷新
            func swatch(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 100, height: 70))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 100, height: 70).fill(); im.unlockFocus()
                return im
            }
            guard let a = History.add(swatch(.systemTeal)),
                  let b = History.add(swatch(.systemRed)) else {
                print("历史写入失败"); NSApp.terminate(nil); return
            }
            let ka = a.lastPathComponent, kb = b.lastPathComponent
            PinRecords.save(kb, origin: NSPoint(x: 200, y: 300), shadow: true,
                            size: NSSize(width: 100, height: 70), edited: true)
            let oldFilter = Settings.historyFilter, oldSearch = Settings.historySearch
            Settings.historyFilter = 2
            Settings.historySearch = "  "
            Settings.historySearch = ""
            let p1 = HistoryPanelController()
            print("记住筛选：seg 段=\(p1.currentFilter)（应为 edited）")
            p1.apply(filter: .original)
            print("切筛选写回偏好：Settings=\(Settings.historyFilter)（应为 1）")
            let uniq = String(kb.dropLast(4))   // 去掉 .png，整段文件名只命中它自己
            p1.apply(filter: .all)              // 先切回「全部」，否则 b 会被「原图」筛掉
            p1.apply(search: uniq)
            print("搜索词写回偏好：\(Settings.historySearch)（应为 \(uniq)）")
            let p2 = HistoryPanelController()
            print("新面板沿用搜索词：\(p2.currentSearch)，命中 \(p2.visibleFiles().count) 条（应为 1）")
            // 删除一条后面板应回调 onChanged（托盘菜单靠它刷新）
            var fired = 0
            p2.onChanged = { fired += 1 }
            p2.apply(filter: .all)
            p2.apply(search: "")
            p2.selectRow(0, extend: false)
            p2.deleteSelectedForTesting()
            print("面板删除后回调 onChanged：\(fired) 次（应为 1）")
            Settings.historyFilter = oldFilter
            Settings.historySearch = oldSearch
            for k in [ka, kb] {
                try? FileManager.default.removeItem(at: History.directory.appendingPathComponent(k))
                try? FileManager.default.removeItem(at: History.originalsDirectory.appendingPathComponent(k))
                PinRecords.remove(k)
            }
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-autoprune") {
            // 1.11.38 自检：自动清理的「到点才跑」判定 + 上次清理记录
            let oldAuto = Settings.historyAutoPrune
            let oldHours = Settings.historyPruneHours
            let oldAt = Settings.historyLastPruneAt
            let oldN = Settings.historyLastPruneCount

            Settings.historyAutoPrune = true
            Settings.historyPruneHours = 6
            Settings.historyLastPruneAt = 0
            print("从没跑过 → 该跑吗：\(AutoPrune.due())（应为 true）")
            let n = AutoPrune.run()
            print("跑了一次：删 \(n) 张 · 记录=\(AutoPrune.summary)")
            print("刚跑完 → 该跑吗：\(AutoPrune.due())（应为 false，没到 6 小时）")
            Settings.historyLastPruneAt = Date().timeIntervalSince1970 - 7 * 3600
            print("把上次时间调到 7 小时前 → 该跑吗：\(AutoPrune.due())（应为 true）")
            Settings.historyAutoPrune = false
            print("关掉自动 → 该跑吗：\(AutoPrune.due())（应为 false）")
            Settings.historyAutoPrune = true
            Settings.historyPruneHours = 0
            print("间隔设 0 → 该跑吗：\(AutoPrune.due())（应为 false）")
            print("记录仍然保留：\(AutoPrune.summary)")

            Settings.historyAutoPrune = oldAuto
            Settings.historyPruneHours = oldHours
            Settings.historyLastPruneAt = oldAt
            Settings.historyLastPruneCount = oldN
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-stitch") {
            // 1.11.40 自检：多选拼长图（统一宽度、说明条、8pt 白边、超高自动分页）
            // 造 1x 的纯色 PNG（不用 lockFocus，那个在 Retina 上会变 2x，尺寸对不上）
            func block(_ c: NSColor, _ w: Int, _ h: Int) -> NSImage {
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = NSSize(width: w, height: h)
                let g = NSGraphicsContext(bitmapImageRep: rep)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = g
                c.setFill()
                NSRect(x: 0, y: 0, width: w, height: h).fill()
                NSGraphicsContext.restoreGraphicsState()
                let im = NSImage(size: NSSize(width: w, height: h))
                im.addRepresentation(rep)
                return im
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snipspot-stitch", isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            func write(_ name: String, _ img: NSImage) -> URL {
                let u = dir.appendingPathComponent(name)
                if let t = img.tiffRepresentation, let rep = NSBitmapImageRep(data: t),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: u)
                }
                return u
            }
            let a = write("a.png", block(.systemRed, 600, 400))
            let b = write("b.png", block(.systemGreen, 900, 300))
            let c = write("c.png", block(.systemBlue, 400, 200))
            let plan = Stitch.plan([a, b, c])
            print("计划：\(plan.pages) 页（应为 1）· 总高 \(Int(plan.height))（应为 1436 = 上下各 8 的留白 + 三张的 18 说明条 + 600/300/450）")

            let pages = Stitch.compose([a, b, c])
            print("实际出图：\(pages.count) 张")
            if let p1 = pages.first, let t = p1.image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: t) {
                let sx = rep.pixelsWide / 2
                func px(_ y: Int) -> String {
                    guard let col = rep.colorAt(x: sx, y: y) else { return "?" }
                    let r = Int(col.redComponent * 255), g = Int(col.greenComponent * 255), bl = Int(col.blueComponent * 255)
                    return "\(r),\(g),\(bl)"
                }
                print("宽 \(rep.pixelsWide) 高 \(rep.pixelsHigh)（应为 900 × 1436）")
                print("第 1 张中部 \(px(326))（应红 255,59,48）· 第 2 张中部 \(px(802))（应绿 40,205,65）· 第 3 张中部 \(px(1203))（应蓝 0,122,255）")
                print("顶部白边 \(px(3))（应为 255,255,255）· 张与张之间 \(px(630))（应为 255,255,255）· 底部白边 \(px(1432))（应为 255,255,255）")
            }

            // 分页：三张 100×8000 的图，每张算下来 8026，20000 一页最多放 2 张
            let t1 = write("t1.png", block(.systemGray, 100, 8000))
            let t2 = write("t2.png", block(.systemGray, 100, 8000))
            let t3 = write("t3.png", block(.systemGray, 100, 8000))
            let tallPlan = Stitch.plan([t1, t2, t3])
            let tallPages = Stitch.compose([t1, t2, t3])
            print("超高：计划 \(tallPlan.pages) 页、实际 \(tallPages.count) 张（都应为 2：一页塞 2 张 16026，第 3 张另起一页 [16060, 8034]）")
            print("每页高度：\(tallPages.map { Int($0.height) })（都不该超过 20000）")

            try? FileManager.default.removeItem(at: dir)
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-tagchip") {
            // 1.11.43 自检：行尾标签色块真的用上了标签自己的颜色（离屏画一遍再取色）
            let w = 460, h = 64
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = NSSize(width: w, height: h)
            let row = HistoryRowView(thumb: nil, ratio: 1.6,
                                     title: "2232 × 1080   12-18 10:31:27",
                                     subtitle: "原图", edited: false, tags: ["需求文档"])
            row.frame = NSRect(x: 0, y: 0, width: w, height: h)
            let gc = NSGraphicsContext(bitmapImageRep: rep)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = gc
            NSColor.windowBackgroundColor.setFill()
            NSRect(x: 0, y: 0, width: w, height: h).fill()
            row.draw(NSRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()

            // 在行尾 chip 那条带子上找最"有颜色"的像素
            var best: (Int, Int, Int, Int) = (0, 0, 0, 0)   // r,g,b,饱和度
            var at = (0, 0)
            for y in 0..<h {
                for x in 0..<w {
                    guard let c = rep.colorAt(x: x, y: y) else { continue }
                    let r = Int(c.redComponent * 255), g = Int(c.greenComponent * 255), b = Int(c.blueComponent * 255)
                    let mx = max(r, max(g, b)), mn = min(r, min(g, b))
                    if mx - mn > best.3 { best = (r, g, b, mx - mn); at = (x, y) }
                }
            }
            print("最浓的像素位置 \(at.0),\(at.1)（位图坐标）")
            let expected = TagPalette.color(for: "需求文档").usingColorSpace(.sRGB)!
            let er = Int(expected.redComponent * 255), eg = Int(expected.greenComponent * 255),
                eb = Int(expected.blueComponent * 255)
            print("行尾最浓的色：\(best.0),\(best.1),\(best.2)（饱和差 \(best.3)）")
            print("标签「需求文档」应得的色：\(TagPalette.key(for: "需求文档")) = \(er),\(eg),\(eb)")
            print("是否同一个色相：\(best.3 > 25)")
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-tagfolder") {
            // 1.11.55 自检：导入时再指一个「图片文件夹」，历史和文件夹一起当候选
            let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("snipspot-tagfolder-test")
            try? FileManager.default.removeItem(at: base)
            let histDir = base.appendingPathComponent("历史", isDirectory: true)
            let imgDir = base.appendingPathComponent("图片", isDirectory: true)
            let deepDir = imgDir.appendingPathComponent("子目录", isDirectory: true)
            let dupDir = base.appendingPathComponent("重名", isDirectory: true)
            for d in [histDir, imgDir, deepDir, dupDir] {
                try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            }

            func shot(_ url: URL, _ variant: Int) {
                let side = 120
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = NSSize(width: side, height: side)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor.white.setFill(); NSRect(x: 0, y: 0, width: side, height: side).fill()
                NSColor(white: 0.55, alpha: 1).setFill()
                if variant == 0 {
                    NSRect(x: 0, y: 104, width: 120, height: 16).fill()
                    NSRect(x: 0, y: 8, width: 26, height: 92).fill()
                    for k in 0..<4 { NSRect(x: 34, y: CGFloat(88 - k * 12), width: 70, height: 5).fill() }
                } else {
                    NSRect(x: 0, y: 104, width: 64, height: 16).fill()
                    NSRect(x: 96, y: 8, width: 24, height: 92).fill()
                    for k in 0..<3 { NSRect(x: 8, y: CGFloat(80 - k * 14), width: 40, height: 5).fill() }
                }
                NSGraphicsContext.restoreGraphicsState()
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
            }

            let inHist = histDir.appendingPathComponent("old-shot.png")
            shot(inHist, 0)
            shot(histDir.appendingPathComponent("note.txt111"), 1)   // 非图片，扫的时候要跳过
            let inFolder = imgDir.appendingPathComponent("renamed-x.png")
            shot(inFolder, 1)
            shot(deepDir.appendingPathComponent("deep-shot.png"), 0)
            // 同名要在两个子目录里造：macOS 默认文件系统不分大小写，同目录换个大小写还是同一个文件
            let dupA = dupDir.appendingPathComponent("甲", isDirectory: true)
            let dupB = dupDir.appendingPathComponent("乙", isDirectory: true)
            try? FileManager.default.createDirectory(at: dupA, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: dupB, withIntermediateDirectories: true)
            shot(dupA.appendingPathComponent("dup.png"), 0)
            shot(dupB.appendingPathComponent("dup.png"), 1)

            let h2 = TagExport.fingerprint2(inFolder)
            // 清单里只留差分指纹，名字也对不上、尺寸时间都空
            let text = "文件名\t标签\t尺寸\t修改时间\t指纹\t指纹2\nold-name.png\t项目A\t\t\t\t\(h2)\n"

            let only = TagImport.plan(text, files: [inHist])
            print("不指文件夹：认不到 · \(only.external.isEmpty && only.missing == ["old-name.png"])")

            let imgs = TagImport.images(in: imgDir)
            print("扫文件夹：找到 \(imgs.count) 张（应 2，跳过 txt）· \(imgs.count == 2)")

            let withFolder = TagImport.plan(text, files: [inHist], extra: imgs)
            print("指了文件夹：靠差分指纹认到 · \(withFolder.external.first?.url.lastPathComponent == "renamed-x.png") 方式「\(withFolder.fuzzy.first?.by ?? "-")」")
            print("认到的是文件夹里的那张、不写进历史那组 · \(withFolder.assigns.isEmpty && withFolder.external.count == 1)")
            print("文件夹对照表有表头 · \(withFolder.externalText().hasPrefix("文件名\t标签\t清单里的名字\t位置"))")

            // 文件夹里重名多份 → 分不清，跳过
            let dups = TagImport.images(in: dupDir)
            let pdup = TagImport.plan("文件名\t标签\nold-name.png\t项目B\n", files: [], extra: dups)
            print("重名多份：扫到 \(dups.count) 张、判重 \(pdup.dupNames.count) 个 · \(pdup.dupNames.count == 1) 名字 \(pdup.dupNames.first ?? "-")")

            // 历史里同名的优先，文件夹里的同名片不用
            let sameName = imgDir.appendingPathComponent("old-shot.png")
            shot(sameName, 1)
            let pSame = TagImport.plan("文件名\t标签\nold-shot.png\t项目C\n", files: [inHist], extra: TagImport.images(in: imgDir))
            print("同名以历史为准 · \(pSame.assigns.first?.url.path == inHist.path) 文件夹那些不参与 · \(pSame.external.isEmpty)")

            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-tagdhash") {
            // 1.11.54 自检：差分指纹（dHash 17×16 = 256 位）对「版式相近但内容不同」的截图区分度
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("snipspot-tagdhash-test")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            /// variant 0/1 是两张版式相近的「截图」：顶栏 + 侧栏 + 几行文字条
            func shot(_ name: String, _ variant: Int) -> URL {
                let side = 120
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = NSSize(width: side, height: side)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor.white.setFill(); NSRect(x: 0, y: 0, width: side, height: side).fill()
                NSColor(white: 0.55, alpha: 1).setFill()
                if variant == 0 {
                    NSRect(x: 0, y: 104, width: 120, height: 16).fill()       // 顶栏通长
                    NSRect(x: 0, y: 8, width: 26, height: 92).fill()          // 左栏
                    for k in 0..<4 { NSRect(x: 34, y: CGFloat(88 - k * 12), width: 70, height: 5).fill() }
                } else {
                    NSRect(x: 0, y: 104, width: 64, height: 16).fill()        // 顶栏半长
                    NSRect(x: 96, y: 8, width: 24, height: 92).fill()         // 右栏
                    for k in 0..<3 { NSRect(x: 8, y: CGFloat(80 - k * 14), width: 40, height: 5).fill() }
                }
                NSGraphicsContext.restoreGraphicsState()
                let url = dir.appendingPathComponent(name)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                return url
            }

            let a = shot("shot-a.png", 0)
            let b = shot("shot-b.png", 1)
            let aAgain = shot("shot-a2.png", 0)

            let ha = TagExport.fingerprint2(a), hb = TagExport.fingerprint2(b)
            print("dHash 长度 \(ha.count)（应 64）· \(ha.count == 64)")
            let same = TagExport.distance(ha, TagExport.fingerprint2(aAgain))
            print("同一张图另存：差 \(same) 位（应 ≤24）· \(same <= 24)")
            let dAB = TagExport.distance(ha, hb)
            let aAB = TagExport.distance(TagExport.fingerprint(a), TagExport.fingerprint(b))
            print("两张近似版式：均值指纹差 \(aAB)/64 · 差分指纹差 \(dAB)/256（差分应 >24）· \(dAB > 24)")

            // 只有差分指纹、名字也改了 → 靠它认人
            let text = "文件名\t标签\t尺寸\t修改时间\t指纹\t指纹2\nrenamed.png\t项目A\t\t\t\t\(hb)\n"
            let plan = TagImport.plan(text, files: [a, b])
            print("靠差分指纹认到 shot-b · \(plan.fuzzy.first?.to == "shot-b.png") 方式「\(plan.fuzzy.first?.by ?? "-")」")
            print("没认错到 shot-a · \(plan.assigns.first?.url.lastPathComponent == "shot-b.png")")

            // 老清单只有均值指纹（第 5 列），照旧能用
            let legacy = "文件名\t标签\t尺寸\t修改时间\t指纹\nrenamed.png\t项目A\t\t\t\(TagExport.fingerprint(b))\n"
            print("老五列清单仍按均值指纹认 · \(TagImport.plan(legacy, files: [a, b]).fuzzy.first?.to == "shot-b.png")")

            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-taghash") {
            // 1.11.53 自检：8×8 均值哈希认人（跟文件名、时间无关），差 ≤8 位算同一张
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("snipspot-taghash-test")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            func makePNG(_ name: String, checker: Bool, scale: CGFloat = 1) -> URL {
                let side = 64
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = NSSize(width: side, height: side)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor.white.setFill(); NSRect(x: 0, y: 0, width: side, height: side).fill()
                NSColor.black.setFill()
                if checker {
                    for y in 0..<8 { for x in 0..<8 where (x + y) % 2 == 0 {
                        NSRect(x: CGFloat(x * 8), y: CGFloat(y * 8), width: 8, height: 8).fill()
                    } }
                } else {
                    NSRect(x: 0, y: 0, width: 32 * scale, height: CGFloat(side)).fill()   // 左半边黑
                }
                NSGraphicsContext.restoreGraphicsState()
                let url = dir.appendingPathComponent(name)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                return url
            }

            let half = makePNG("half.png", checker: false)
            let halfAgain = makePNG("half-again.png", checker: false)          // 同一张图另存一份
            let checker = makePNG("checker.png", checker: true)
            let halfScaled = makePNG("half-scaled.png", checker: false, scale: 0.9)

            let h1 = TagExport.fingerprint(half)
            let h2 = TagExport.fingerprint(halfAgain)
            let h3 = TagExport.fingerprint(checker)
            let h4 = TagExport.fingerprint(halfScaled)
            print("指纹长度 \(h1.count)（应 16）· \(h1.count == 16) 值 \(h1)")
            print("同一张图另存：差 \(TagExport.distance(h1, h2)) 位（应 ≤8）· \(TagExport.distance(h1, h2) <= 8)")
            print("另一张图：差 \(TagExport.distance(h1, h3)) 位（应 >8）· \(TagExport.distance(h1, h3) > 8)")
            print("内容偏一点：差 \(TagExport.distance(h1, h4)) 位 · \(TagExport.distance(h1, h4))")

            // 只有指纹、没有尺寸/时间，文件名也改了 → 靠指纹认人
            let byHash = "文件名\t标签\t尺寸\t修改时间\t指纹\nrenamed.png\t项目A\t\t\t\(h1)\n"
            let p1 = TagImport.plan(byHash, files: [half, checker])
            print("指纹认到 half.png · \(p1.fuzzy.first?.to == "half.png") 方式「\(p1.fuzzy.first?.by ?? "-")」")
            print("指纹优先于尺寸+时间（只给指纹也能认）· \(p1.assigns.count == 1)")
            print("另一张图的指纹不会认错 · \(TagImport.plan("文件名\t标签\t\t\t指纹\nrenamed.png\t项目B\t\t\t\(h3)\n", files: [half, checker]).fuzzy.first?.to == "checker.png")")

            // 指纹对不上、尺寸时间也没有 → missing
            print("对不上就进 missing · \(TagImport.plan("文件名\t标签\t\t\t指纹\ngone.png\t项目C\t\t\t0123456789abcdef\n", files: [half]).missing == ["gone.png"])")

            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-tagfuzzy") {
            // 1.11.52 自检：文件名对不上时，靠「尺寸 + 修改时间」认人；老的两列格式照旧按名字认
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("snipspot-tagfuzzy-test")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            func makePNG(_ name: String, w: Int, h: Int, date: Date) -> URL {
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = NSSize(width: w, height: h)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSColor.systemTeal.setFill()
                NSRect(x: 0, y: 0, width: w, height: h).fill()
                NSGraphicsContext.restoreGraphicsState()
                let url = dir.appendingPathComponent(name)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
                return url
            }

            let when = Date(timeIntervalSince1970: 1_766_000_000)
            let real = makePNG("real.png", w: 60, h: 40, date: when)
            let other = makePNG("other.png", w: 60, h: 40, date: when.addingTimeInterval(86400))
            let stamp = TagExport.dateFormat.string(from: when)

            PinRecords.setTags(real.lastPathComponent, ["项目A"])
            let row = TagExport.mappingLines([real])
            print("表头：\(row[0]) · \(row[0] == "文件名\t标签\t尺寸\t修改时间\t指纹\t指纹2")")
            print("数据行：\(row.count > 1 ? row[1] : "-") · \(row.count > 1 && row[1].hasPrefix("real.png\t项目A\t60x40\t\(stamp)\t"))")

            // 清单里写的是旧名字（本机没有），尺寸+时间指向 real.png
            let archived = "标签\t张数\t颜色\n项目A\t1\t蓝\n\n文件名\t标签\t尺寸\t修改时间\n"
                + "old-name.png\t项目A\t60x40\t\(stamp)\n"
                + "gone.png\t项目B\t60x40\t2020-01-01 00:00\n"
            PinRecords.setTags(real.lastPathComponent, [])
            PinRecords.setTags(other.lastPathComponent, [])

            let p1 = TagImport.plan(archived, files: [real, other])
            print("模糊认人 \(p1.fuzzy.count) 条（应 1）· \(p1.fuzzy.count == 1) \(p1.fuzzy.first.map { "\($0.from) → \($0.to)" } ?? "")")
            print("认到的是 real.png · \(p1.fuzzy.first?.to == "real.png")")
            print("要写 1 张 · \(p1.assigns.count == 1)")
            print("gone.png 进 missing · \(p1.missing == ["gone.png"])")

            // 时间差超过 2 分钟就不认
            let far = "文件名\t标签\t尺寸\t修改时间\nold2.png\t项目A\t60x40\t\(TagExport.dateFormat.string(from: when.addingTimeInterval(600)))\n"
            print("差 10 分钟不认 · \(TagImport.plan(far, files: [real]).missing.count == 1)")

            // 尺寸不同也不认
            let wrongSize = "文件名\t标签\t尺寸\t修改时间\nold3.png\t项目A\t600x400\t\(stamp)\n"
            print("尺寸不同不认 · \(TagImport.plan(wrongSize, files: [real]).missing.count == 1)")

            // 老格式（两列）照旧按文件名认
            let legacy = "文件名\t标签\nreal.png\t项目C\n"
            let p2 = TagImport.plan(legacy, files: [real])
            print("老两列格式仍按名字认 · \(p2.assigns.count == 1 && p2.assigns.first?.url.lastPathComponent == "real.png")")

            // 缺失清单的文案
            print("缺失清单：\(p1.missingText().split(separator: "\n").count) 行 · \(p1.missingText().contains("gone.png\t本机没有同名文件"))")

            TagImport.apply(p1)
            print("写回后 real.png 的标签 · \(PinRecords.tags(real.lastPathComponent).joined(separator: ","))")
            PinRecords.setTags(real.lastPathComponent, [])
            PinRecords.setTags(other.lastPathComponent, [])
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-tagimport") {
            // 1.11.51 自检：读回清单 → 还原配色 + 把标签贴回文件 + 找不到的列出来
            let savedColors = Settings.tagColors
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("snipspot-tagimport-test")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let a = dir.appendingPathComponent("alpha.png")
            try? Data().write(to: a)
            PinRecords.setTags(a.lastPathComponent, [])

            // LF 版（mac 导出）与 CRLF 版（win 导出）都要认
            let lf = "标签\t张数\t颜色\n项目A\t2\t红\n紧急\t1\t蓝\n\n文件名\t标签\nalpha.png\t项目A,紧急\nghost.png\t项目B\n"
            let crlf = lf.replacingOccurrences(of: "\n", with: "\r\n")

            let p1 = TagImport.plan(lf, files: [a])
            print("配色待改 \(p1.colors.count)（应 2）· \(p1.colors.count == 2)")
            print("项目A → red · \(p1.colors.contains { $0.tag == "项目A" && $0.key == "red" })")
            print("要写的文件 \(p1.assigns.count)（应 1）· \(p1.assigns.count == 1)")
            print("alpha 的标签 · \(p1.assigns.first?.tags.joined(separator: ",") ?? "-") · \(p1.assigns.first?.tags == ["紧急", "项目A"])")
            print("找不到 ghost.png · \(p1.missing == ["ghost.png"])")
            print("新标签 \(p1.newTags) · \(p1.newTags.contains("项目A") && p1.newTags.contains("项目B"))")

            let p2 = TagImport.plan(crlf, files: [a])
            print("CRLF 版同结果 · \(p2.colors.count == 2 && p2.assigns.count == 1 && p2.missing.count == 1)")

            let n = TagImport.apply(p1)
            print("写入 \(n) 张 · \(n == 1)，alpha 现在是 \(PinRecords.tags(a.lastPathComponent).joined(separator: ","))")
            print("配色落库 · \(TagPalette.storedKey(for: "项目A") == "red")")
            let again = TagImport.plan(lf, files: [a])
            print("再导一次只剩 1 条找不到、0 处改动 · \(again.colors.isEmpty && again.assigns.isEmpty && again.missing.count == 1)")

            Settings.tagColors = savedColors
            PinRecords.setTags(a.lastPathComponent, [])
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-tagexport") {
            // 1.11.50 自检：标签清单 txt 的表头、汇总行、可选的「文件名 → 标签」映射
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("snipspot-tagexport-test")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let a = dir.appendingPathComponent("alpha.png")
            let b = dir.appendingPathComponent("beta.png")
            for u in [a, b] {
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 60, pixelsHigh: 40,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = NSSize(width: 60, height: 40)
                try? rep.representation(using: .png, properties: [:])?.write(to: u)
            }
            PinRecords.setTags(a.lastPathComponent, ["项目A", "紧急"])
            PinRecords.setTags(b.lastPathComponent, ["项目A"])

            let counts: [(tag: String, count: Int)] = [("项目A", 2), ("紧急", 1)]
            let summary = TagExport.tagLines(counts)
            print("汇总表头：\(summary[0])（应「标签\t张数\t颜色」）· \(summary[0] == "标签\t张数\t颜色")")
            let want = "项目A\t2\t\(TagPalette.name(TagPalette.key(for: "项目A")))"
            print("汇总行：\(summary[1])（应 \(want)）· \(summary[1] == want)")

            let map = TagExport.mappingLines([a, b])
            print("映射表头：\(map[0])（应六列）· \(map[0] == "文件名\t标签\t尺寸\t修改时间\t指纹\t指纹2")")
            print("映射行（按字典序）：\(map[1]) · \(map[1].hasPrefix("alpha.png\t紧急,项目A\t60x40\t"))")
            print("映射行 2：\(map[2]) · \(map[2].hasPrefix("beta.png\t项目A\t60x40\t"))")

            let only = TagExport.body(counts: counts, files: [a, b], withMapping: false)
            print("不带映射时 2 行（表头+2 标签）· \(only.split(separator: "\n").count == 3 && !only.contains("\t\n"))")
            let full = TagExport.body(counts: counts, files: [a, b], withMapping: true)
            print("带映射共 \(full.split(separator: "\n").count) 行（3 汇总 + 空行 + 3 映射；split 丢空行故为 6）· \(full.split(separator: "\n").count == 6 && full.contains("\n\n"))")
            print("文件名：\(TagExport.defaultName(withMapping: true)) / \(TagExport.defaultName(withMapping: false))")

            let out = dir.appendingPathComponent("标签清单.txt")
            print("写盘成功 · \(TagExport.write(full, to: out)) 字节 \((try? Data(contentsOf: out).count) ?? -1)")
            print("表头六列写到盘上 · \((try? String(contentsOf: out, encoding: .utf8))?.contains("文件名\t标签\t尺寸\t修改时间\t指纹\t指纹2") == true)")

            PinRecords.setTags(a.lastPathComponent, [])
            PinRecords.setTags(b.lastPathComponent, [])
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-searchrec") {
            // 1.11.49 自检：最近搜索只留 5 条、重复提前、Esc 清空
            let saved = Settings.recentSearches
            Settings.recentSearches = []
            for w in ["a", "b", "c", "d", "e", "f"] { Settings.noteSearch(w) }
            print("记 6 条后剩下：\(Settings.recentSearches)（应为 f,e,d,c,b）· \(Settings.recentSearches == ["f", "e", "d", "c", "b"])")
            Settings.noteSearch("c")
            print("再搜 c：\(Settings.recentSearches)（应为 c,f,e,d,b）· \(Settings.recentSearches == ["c", "f", "e", "d", "b"])")
            Settings.noteSearch("   ")
            print("记空串不涨：\(Settings.recentSearches.count)（应 5）· \(Settings.recentSearches.count == 5)")

            let p = HistoryPanelController()
            let after = p.debugEscSearch("#项目A 1920x1080")
            print("按 Esc 之后搜索框：「\(after)」（应为空）· \(after.isEmpty)")
            Settings.recentSearches = saved
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-searchq") {
            // 1.11.47 自检：#标签 / 1920x1080 两种写法都认，普通词不受影响
            let parse = [("1920x1080", (1920, 1080)), ("1920×1080", (1920, 1080)),
                         ("1920 * 1080", (1920, 1080)), ("abc", nil), ("1920x", nil)] as [(String, (Int, Int)?)]
            for (text, want) in parse {
                let got = HistoryPanelController.sizeQuery(text)
                let ok = (got == nil && want == nil) || (got != nil && want != nil && got!.0 == want!.0 && got!.1 == want!.1)
                print("尺寸解析「\(text)」→ \(got.map { "\($0.0)×\($0.1)" } ?? "nil")（应 \(want.map { "\($0.0)×\($0.1)" } ?? "nil")）· \(ok)")
            }

            // 造一张 300×200 的图，挂两个标签，按真实路径判断命中
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("snipspot-searchq-test")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = dir.appendingPathComponent("SnipSpot-searchq-300x200.png")
            let img = NSImage(size: NSSize(width: 300, height: 200))
            img.lockFocus()
            NSColor.systemPink.setFill()
            NSRect(x: 0, y: 0, width: 300, height: 200).fill()
            img.unlockFocus()
            if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: f)
            }
            PinRecords.setTags(f.lastPathComponent, ["项目A", "紧急"])

            let p = HistoryPanelController()
            // Retina 下 lockFocus 出来的是 2 倍像素，按文件里真实的宽高来测，别写死 300×200
            let real = CaptureThumbnail.load(url: f)
            let rw = real?.width ?? 300, rh = real?.height ?? 200
            print("测试图真实像素：\(rw)×\(rh)")
            var cases: [(String, Bool)] = [("#项目A", true), ("#紧急", true), ("#项目B", false),
                                           ("\(rw)x\(rh)", true), ("\(rw)×\(rh)", true),
                                           ("\(rw + 7)x\(rh)", false),
                                           ("SnipSpot-searchq", true), ("zzz-nothing", false),
                                           ("SnipSpot #项目A", true), ("SnipSpot #项目B", false),
                                           ("\(rw)x\(rh) #紧急", true), ("\(rw)x\(rh) #项目B", false),
                                           ("#项目A #紧急", true)]
            for (q, want) in cases {
                let got = p.debugMatch(f, query: q)
                print("搜索「\(q)」→ \(got ? "命中" : "不命中")（应 \(want ? "命中" : "不命中")）· \(got == want)")
            }
            PinRecords.setTags(f.lastPathComponent, [])
            try? FileManager.default.removeItem(at: dir)
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-panelalign") {
            // 1.11.46 自检：顶栏分段控件和列表里缩略图的左缘要对齐
            let p = HistoryPanelController()
            p.showWindow(nil)
            p.window?.setFrame(NSRect(x: 200, y: 200, width: 560, height: 620), display: true)
            let a = p.debugAlign()
            print("顶栏左缘 \(a.seg) · 列表缩略图左缘 \(a.row) · 差 \(a.row - a.seg)（应 0.0）")
            print("对齐：\(abs(a.row - a.seg) < 0.01)")
            p.window?.close()
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-chipdark") {
            // 1.11.45 自检：深色外观下标签块的底要更浓（16% → 26%），否则深色面板上糊成一片
            let oldApp = NSApp.appearance
            NSApp.appearance = NSAppearance(named: .aqua)
            let light = TagPalette.chipFillAlpha
            NSApp.appearance = NSAppearance(named: .darkAqua)
            let dark = TagPalette.chipFillAlpha
            print("浅色外观 fill alpha：\(String(format: "%.2f", light))（应 0.16）")
            print("深色外观 fill alpha：\(String(format: "%.2f", dark))（应 0.26）")
            print("深色更浓：\(dark > light)")

            let w = 460, h = 64
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = NSSize(width: w, height: h)
            let row = HistoryRowView(thumb: nil, ratio: 1.6,
                                     title: "2232 × 1080   12-18 10:31:27",
                                     subtitle: "原图", edited: false, tags: ["需求文档"])
            row.frame = NSRect(x: 0, y: 0, width: w, height: h)
            let gc = NSGraphicsContext(bitmapImageRep: rep)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = gc
            NSColor(calibratedWhite: 0.12, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: w, height: h).fill()
            row.draw(NSRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()

            var best: (Int, Int, Int, Int) = (0, 0, 0, 0)
            var at = (0, 0)
            for y in 0..<h {
                for x in 0..<w {
                    guard let c = rep.colorAt(x: x, y: y) else { continue }
                    let r = Int(c.redComponent * 255), g = Int(c.greenComponent * 255), b = Int(c.blueComponent * 255)
                    let mx = max(r, max(g, b)), mn = min(r, min(g, b))
                    if mx - mn > best.3 { best = (r, g, b, mx - mn); at = (x, y) }
                }
            }
            print("深色底上最浓的像素：\(best.0),\(best.1),\(best.2)（位置 \(at.0),\(at.1)，饱和差 \(best.3)）")
            print("比底色(31,31,31)明显有颜色：\(best.3 > 25)")
            NSApp.appearance = oldApp
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-tagcolor") {
            // 1.11.43 自检：标签配色（自动色稳定、手动色可存可清、改名搬色）
            let saved = Settings.tagColors
            Settings.tagColors = [:]

            let t1 = TagPalette.key(for: "需求文档")
            let t2 = TagPalette.key(for: "需求文档")
            print("自动色稳定：\(t1) / \(t2)（应相同）｜是合法色 \(TagPalette.entry(t1) != nil)")

            var seen = Set<String>()
            for name in ["项目A", "项目B", "待跟进", "紧急", "设计稿", "参考", "bug", "归档"] {
                seen.insert(TagPalette.key(for: name))
            }
            print("8 个标签分布到 \(seen.count) 种颜色（应 > 1）：\(seen.sorted().joined(separator: ","))")

            TagPalette.setColor("red", for: "需求文档")
            print("手动指定 → \(TagPalette.describe("需求文档"))（应为 red）· 存下来 \(TagPalette.storedKey(for: "需求文档") ?? "无")")

            TagPalette.setColor(nil, for: "需求文档")
            let back = TagPalette.key(for: "需求文档")
            print("清掉手动色 → 回到自动 \(back)（应与 \(t1) 相同）· 存的记录 \(TagPalette.storedKey(for: "需求文档") ?? "无")")

            TagPalette.setColor("purple", for: "旧名字")
            TagPalette.setColor("purple", for: "新名字")
            TagPalette.setColor(nil, for: "旧名字")
            print("改名搬色：新名字 \(TagPalette.describe("新名字"))（应为 purple）· 旧名字已清 \(TagPalette.storedKey(for: "旧名字") == nil)")

            Settings.tagColors = saved
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-daypdf") {
            // 1.11.42 自检：按天导出 PDF（一天一个、每页一张图）与整天打包 zip
            func block2(_ c: NSColor, _ w: Int, _ h: Int) -> NSImage {
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0)!
                rep.size = NSSize(width: w, height: h)
                let g = NSGraphicsContext(bitmapImageRep: rep)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = g
                c.setFill()
                NSRect(x: 0, y: 0, width: w, height: h).fill()
                NSGraphicsContext.restoreGraphicsState()
                let im = NSImage(size: NSSize(width: w, height: h))
                im.addRepresentation(rep)
                return im
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snipspot-dayexport", isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            func make(_ name: String, _ c: NSColor, _ w: Int, _ h: Int, daysAgo: Int) -> URL? {
                let im = block2(c, w, h)
                guard let t = im.tiffRepresentation, let rep = NSBitmapImageRep(data: t),
                      let png = rep.representation(using: .png, properties: [:]) else { return nil }
                let u = dir.appendingPathComponent(name)
                try? png.write(to: u)
                let d = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!
                try? FileManager.default.setAttributes([.modificationDate: d], ofItemAtPath: u.path)
                return u
            }
            var files: [URL] = []
            for i in 0..<3 {
                if let u = make("today-\(i).png", .systemRed, 800 + i * 40, 500, daysAgo: 0) { files.append(u) }
            }
            if let u = make("yesterday.png", .systemGreen, 1200, 900, daysAgo: 1) { files.append(u) }

            let days = DayExport.days(of: files)
            print("分组：\(days.count) 天（应为 2）· " + days.map { "\($0.key) \($0.files.count) 张" }.joined(separator: " / "))

            guard let d0 = days.first else { print("分组失败"); NSApp.terminate(nil); return }
            let pdfURL = dir.appendingPathComponent("out.pdf")
            let pages = DayExport.writePDF(d0, to: pdfURL)
            var pdfPages = -1
            if let doc = CGPDFDocument(pdfURL as CFURL) { pdfPages = doc.numberOfPages }
            var w0 = 0.0, h0 = 0.0
            if let doc = CGPDFDocument(pdfURL as CFURL), let pg = doc.page(at: 1) {
                let r = pg.getBoxRect(.mediaBox)
                w0 = Double(r.width); h0 = Double(r.height)
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: pdfURL.path)[.size] as? Int) ?? 0
            print("PDF：写入 \(pages) 页 · 文件里 \(pdfPages) 页（都应为 \(d0.files.count)）· 页面 \(Int(w0))×\(Int(h0))（应为 A4 595×842）· \(size ?? 0) 字节")

            // 把第 1 页画回位图，看看图到底有没有画上去（第 1 张是纯红）
            if let doc = CGPDFDocument(pdfURL as CFURL), let pg = doc.page(at: 1) {
                let cw = 595, ch = 842
                let rp = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: cw, pixelsHigh: ch,
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                          isPlanar: false, colorSpaceName: .deviceRGB,
                                          bytesPerRow: 0, bitsPerPixel: 0)!
                rp.size = NSSize(width: cw, height: ch)
                let gc = NSGraphicsContext(bitmapImageRep: rp)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = gc
                let c = gc.cgContext
                c.setFillColor(CGColor(gray: 0.5, alpha: 1))
                c.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
                c.saveGState()
                c.scaleBy(x: 1, y: 1)
                c.drawPDFPage(pg)
                c.restoreGState()
                NSGraphicsContext.restoreGraphicsState()
                func px(_ x: Int, _ y: Int) -> String {
                    guard let col = rp.colorAt(x: x, y: y) else { return "?" }
                    return "\(Int(col.redComponent * 255)),\(Int(col.greenComponent * 255)),\(Int(col.blueComponent * 255))"
                }
                print("第 1 页正中 \(px(297, 440))（应接近红 255,59,48）· 左上角纸边 \(px(8, 8))（应为白 255,255,255）")
            }

            let zipURL = dir.appendingPathComponent("out.zip")
            let packed = DayExport.writeZip(d0, to: zipURL)
            let unz = dir.appendingPathComponent("unz", isDirectory: true)
            try? FileManager.default.createDirectory(at: unz, withIntermediateDirectories: true)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", zipURL.path, unz.path]
            try? p.run(); p.waitUntilExit()
            let inside = ((try? FileManager.default.contentsOfDirectory(atPath: unz.path)) ?? []).sorted()
            print("ZIP：打包 \(packed) 张 · 解开后 \(inside.count) 个文件（都应为 \(d0.files.count)）· 名字 \(inside.prefix(3).joined(separator: ","))")

            try? FileManager.default.removeItem(at: dir)
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-ocrpick") {
            // 1.11.41 自检：OCR 模式下「点一下自动识别出来的矩形」也要进识别
            let w = 400, h = 200
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = NSSize(width: w, height: h)
            let g = NSGraphicsContext(bitmapImageRep: rep)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = g
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: w, height: h).fill()
            NSGraphicsContext.restoreGraphicsState()
            let cg = rep.cgImage!
            let img = NSImage(size: NSSize(width: w, height: h))
            img.addRepresentation(rep)
            let shot = ScreenShot(screen: NSScreen.main ?? NSScreen.screens[0], cg: cg,
                                  image: img, pixelated: img, sampler: nil, scale: 1)
            let view = OverlayView(shot: shot, controller: CaptureController.shared)
            view.frame = NSRect(x: 0, y: 0, width: w, height: h)
            view.ocrOnRelease = true

            var got: [NSRect] = []
            OverlayView.debugOCRProbe = { got.append($0) }

            let target = NSRect(x: 20, y: 30, width: 120, height: 60)
            view.debugHoverClick(target)
            let r0 = got.first
            print("点选自动识别的矩形：交接 \(got.count) 次（应为 1）· 区域 \(r0.map { "\(Int($0.width))×\(Int($0.height))" } ?? "无")（应为 120×60）")
            print("选区尺寸 \(Int(view.debugSelRect.width))×\(Int(view.debugSelRect.height))（应为 120×60）· 尺寸相等 \(r0 == target)")

            // 再点第二块：每次点击都要重新交接，不能只认第一次
            got.removeAll()
            let target2 = NSRect(x: 200, y: 100, width: 90, height: 40)
            view.debugHoverClick(target2)
            print("再点第二块：交接 \(got.count) 次（应为 1）· 区域 \(got.first.map { "\(Int($0.width))×\(Int($0.height))" } ?? "无")（应为 90×40）")

            OverlayView.debugOCRProbe = nil
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-histgroup") {
            // 1.11.39 自检：按日期分节（今天 / 昨天 / 更早）与每节的张数·占用
            func swatch2(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 100, height: 70))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 100, height: 70).fill(); im.unlockFocus()
                return im
            }
            var made: [URL] = []
            for c in [NSColor.systemGreen, .systemOrange, .systemPurple] {
                guard let u = History.add(swatch2(c)) else {
                    print("写入失败"); NSApp.terminate(nil); return
                }
                made.append(u); usleep(30000)
            }
            // 三个文件分别伪装成 今天 / 昨天 / 3 天前
            let cal = Calendar.current
            let now = Date()
            let offsets = [0, -1, -3]
            for (i, u) in made.enumerated() {
                if let d = cal.date(byAdding: .day, value: offsets[i], to: now) {
                    try? FileManager.default.setAttributes([.modificationDate: d], ofItemAtPath: u.path)
                }
            }
            Settings.historyFilter = 0
            Settings.historySearch = ""
            Settings.historySort = 0
            let p = HistoryPanelController()
            p.apply(filter: .all)
            p.apply(search: "")
            let g = p.debugDayGroups()
            print("共分 \(g.count) 天（至少 3 天：今天 / 昨天 / 3 天前，其余是历史里本来就有的）：")
            for line in g.prefix(4) { print("  \(line)") }
            print("第一行是今天吗：\(g.first?.hasPrefix("今天") == true)")
            print("第二行是昨天吗：\(g.dropFirst().first?.hasPrefix("昨天") == true)")
            for u in made { History.delete(u.lastPathComponent) }
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-histprune") {
            // 1.11.37 自检：清理规则（条数 / 天数 / 保护标签）、计划与实际删除一致
            func sw6(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 60, height: 44))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 60, height: 44).fill(); im.unlockFocus()
                return im
            }
            let oldCount = Settings.historyMaxCount
            let oldMB = Settings.historyMaxMB
            let oldDays = Settings.historyKeepDays
            let oldProtect = Settings.historyProtectTagged
            Settings.historyMaxCount = 1000
            Settings.historyMaxMB = 0
            Settings.historyKeepDays = 0

            var made: [URL] = []
            for i in 0..<5 {
                guard let u = History.add(sw6(i % 2 == 0 ? .systemRed : .systemGray)) else {
                    print("写入失败"); NSApp.terminate(nil); return
                }
                made.append(u); usleep(30000)
            }
            // 给「历史里最旧的两张」打标签（不一定就是刚建的那几张），验证条数闸会跳过它们
            let oldestTwo = Array(History.files().suffix(2))
            for u in oldestTwo { PinRecords.setTags(u.lastPathComponent, ["保护我"]) }

            Settings.historyProtectTagged = true
            let base = History.count()
            Settings.historyMaxCount = base - 2          // 想砍掉 2 张
            let plan = History.prunePlan()
            print("带保护：计划删 \(plan.urls.count) 张（应为 2）· 被删的里有标签吗：\(plan.urls.contains { !PinRecords.tags($0.lastPathComponent).isEmpty })（应为 false）")
            let taggedAlive = oldestTwo.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
            print("打了标签的两张都还在：\(taggedAlive)（应为 true）")
            let n = History.prune()
            print("实际删了 \(n) 张（应与计划一致 = \(plan.urls.count)）· 现在 \(History.count()) 条")

            // 关掉保护：同样上限，这回该轮到最旧的（带标签的）被删
            Settings.historyProtectTagged = false
            Settings.historyMaxCount = History.count() - 1
            let plan2 = History.prunePlan()
            print("关保护：计划删 \(plan2.urls.count) 张 · 会删到带标签的吗：\(plan2.urls.contains { !PinRecords.tags($0.lastPathComponent).isEmpty })（应为 true，最旧的正是带标签那张）")
            History.prune()

            // 天数闸：把一张的修改时间改到 40 天前，规则设成 30 天
            Settings.historyMaxCount = 1000
            Settings.historyKeepDays = 30
            if let victim = made.last {
                try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86400)],
                                                       ofItemAtPath: victim.path)
            }
            let plan3 = History.prunePlan()
            print("天数闸：计划删 \(plan3.urls.count) 张（应为 1）")

            Settings.historyMaxCount = oldCount
            Settings.historyMaxMB = oldMB
            Settings.historyKeepDays = oldDays
            Settings.historyProtectTagged = oldProtect
            for f in made + oldestTwo {
                History.delete(f.lastPathComponent)
            }
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-histexport") {
            // 1.11.36 自检：导出带标签清单、文件名加标签前缀
            func sw5(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 100, height: 70))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 100, height: 70).fill(); im.unlockFocus()
                return im
            }
            guard let f1 = History.add(sw5(.systemGreen)), let f2 = History.add(sw5(.systemBlue)) else {
                print("写入失败"); NSApp.terminate(nil); return
            }
            PinRecords.setTags(f1.lastPathComponent, ["项目A", "待整理"])
            // f2 故意不给标签，验证清单里的占位与「不加前缀」

            let dump = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("snipspot-export-test-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.createDirectory(at: dump, withIntermediateDirectories: true)

            let p5 = HistoryPanelController()
            let plain = p5.export([f1, f2], to: dump)
            print("原样导出：\(plain) 张 · 目录里有清单吗：\(FileManager.default.fileExists(atPath: dump.appendingPathComponent("标签清单.txt").path))（应为 false）")
            print("原名还在：\(FileManager.default.fileExists(atPath: dump.appendingPathComponent(f1.lastPathComponent).path))")

            let dump2 = dump.appendingPathComponent("with-tags")
            try? FileManager.default.createDirectory(at: dump2, withIntermediateDirectories: true)
            let n2 = p5.export([f1, f2], to: dump2, manifest: true, tagPrefix: true)
            let manifestURL = dump2.appendingPathComponent("标签清单.txt")
            let text = (try? String(contentsOf: manifestURL, encoding: .utf8)) ?? "(没有清单)"
            print("带清单导出：\(n2) 张（应为 2）")
            print("前缀文件名：\(FileManager.default.fileExists(atPath: dump2.appendingPathComponent("待整理_项目A_" + f1.lastPathComponent).path))（应为 true）")
            print("清单内容↓")
            print(text.trimmingCharacters(in: .whitespacesAndNewlines))

            try? FileManager.default.removeItem(at: dump)
            for f in [f1, f2] {
                try? FileManager.default.removeItem(at: f)
                try? FileManager.default.removeItem(at: History.originalsDirectory.appendingPathComponent(f.lastPathComponent))
                PinRecords.remove(f.lastPathComponent)
            }
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-histtags4") {
            // 1.11.35 自检：多标签取交集、chips 重建、「回到全部」清筛选、筛选条件记忆
            func sw4(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 80, height: 60))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 80, height: 60).fill(); im.unlockFocus()
                return im
            }
            var fs4: [URL] = []
            for c in [NSColor.systemTeal, .systemIndigo, .systemBrown] {
                guard let u = History.add(sw4(c)) else { print("写入失败"); NSApp.terminate(nil); return }
                fs4.append(u); usleep(30000)
            }
            PinRecords.setTags(fs4[0].lastPathComponent, ["TF-A", "TF-B"])
            PinRecords.setTags(fs4[1].lastPathComponent, ["TF-A"])
            PinRecords.setTags(fs4[2].lastPathComponent, ["TF-B"])

            Settings.historyFilter = 0
            Settings.historySearch = ""
            Settings.historySort = 0
            Settings.historyTags = []
            let p4 = HistoryPanelController()
            p4.apply(filter: .all)
            p4.apply(search: "")
            let total = p4.visibleFiles().count
            p4.apply(tag: "TF-A")
            print("只筛 TF-A：\(p4.visibleFiles().count) 条（应为 2，全部 \(total) 条）")
            p4.setTagsForTesting(["TF-A", "TF-B"])
            print("TF-A ∩ TF-B：\(p4.visibleFiles().count) 条（应为 1）")
            print("chips 记录：\(p4.currentTags)（应为 [TF-A, TF-B]，取交集）")
            print("写进偏好：\(Settings.historyTags)（应为 [TF-A, TF-B]）")
            p4.setTagsForTesting(["TF-B"])
            print("只要 TF-B：\(p4.visibleFiles().count) 条（应为 2）")
            p4.apply(tag: nil)
            print("清空后：\(p4.visibleFiles().count) 条（应 = \(total)）")

            for f in fs4 {
                try? FileManager.default.removeItem(at: f)
                try? FileManager.default.removeItem(at: History.originalsDirectory.appendingPathComponent(f.lastPathComponent))
                PinRecords.remove(f.lastPathComponent)
            }
            Settings.historyTags = []
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-histtag3") {
            // 1.11.34 自检：标签计数、改名合并（含错字合并）、摘标签
            func sw(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 90, height: 70))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 90, height: 70).fill(); im.unlockFocus()
                return im
            }
            var fs: [URL] = []
            for c in [NSColor.systemRed, .systemYellow, .systemPurple] {
                guard let u = History.add(sw(c)) else { print("写入失败"); NSApp.terminate(nil); return }
                fs.append(u); usleep(30000)
            }
            PinRecords.setTags(fs[0].lastPathComponent, ["项目A", "项A"])
            PinRecords.setTags(fs[1].lastPathComponent, ["项A", "待整理"])
            PinRecords.setTags(fs[2].lastPathComponent, ["项目A"])

            let counts = PinRecords.tagCounts()
            print("标签数：\(counts.count)（应为 3）· 最多的是：\(counts[0].tag) \(counts[0].count) 条")

            let merged = PinRecords.renameTag("项A", to: "项目A")
            print("把错字「项A」并进「项目A」：改了 \(merged) 条（应为 2）")
            print("合并后标签表：\(PinRecords.allTags())（应为 [待整理, 项目A]）")
            print("A 条去重：\(PinRecords.tags(fs[0].lastPathComponent))（应为 [项目A]，不出现两个）")

            let p = HistoryPanelController()
            let stripped = p.applyTagOps(files: [fs[2]], add: [], remove: ["项目A"], typed: [])
            print("从 C 条摘掉项目A：改 \(stripped) 条 · 现在 \(PinRecords.tags(fs[2].lastPathComponent))（应为空）")

            let same = PinRecords.renameTag("待整理", to: "待整理 ")
            print("名字前后加空格（去掉后同名）：改 \(same) 条（应为 0，等于没改）")
            print("改名后「待整理」还在：\(PinRecords.allTags().contains("待整理"))")

            for f in fs {
                try? FileManager.default.removeItem(at: f)
                try? FileManager.default.removeItem(at: History.originalsDirectory.appendingPathComponent(f.lastPathComponent))
                PinRecords.remove(f.lastPathComponent)
            }
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-histtag2") {
            // 1.11.33 自检：标签三态增删（加 / 删 / 新标签互不干扰）、行尾 chips、滚动压悬停
            func swatch2(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 100, height: 80))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 100, height: 80).fill(); im.unlockFocus()
                return im
            }
            var files: [URL] = []
            for c in [NSColor.systemPink, .systemGreen, .systemBlue] {
                guard let u = History.add(swatch2(c)) else { print("写入失败"); NSApp.terminate(nil); return }
                files.append(u)
                usleep(30000)
            }
            PinRecords.setTags(files[0].lastPathComponent, ["项目A", "待整理"])
            PinRecords.setTags(files[1].lastPathComponent, ["项目A"])

            let p = HistoryPanelController()
            let chips = TagChipsView(files: files, allTags: ["项目A", "待整理"])
            print("chips 初始：加 \(chips.addTags.count) 删 \(chips.removeTags.count)（应为 0 / 0）")

            let n = p.applyTagOps(files: files, add: ["新"], remove: ["待整理"], typed: ["临时"])
            print("改了 \(n) 条（应为 3）")
            print("A 条：\(PinRecords.tags(files[0].lastPathComponent))（应为 项目A 新 临时）")
            print("B 条：\(PinRecords.tags(files[1].lastPathComponent))（应为 项目A 新 临时，B 自己的项目A没被洗）")
            print("C 条：\(PinRecords.tags(files[2].lastPathComponent))（应为 新 临时）")

            let again = p.applyTagOps(files: files, add: ["新"], remove: [], typed: [])
            print("重复加已有标签：改 \(again) 条（应为 0，幂等）")

            HistoryRowView.hoverAllowed = false
            print("滚动期悬停开关：\(HistoryRowView.hoverAllowed)（应 false）")
            HistoryRowView.hoverAllowed = true

            let row = HistoryRowView(thumb: nil, ratio: 1.5, title: "100 × 80   x",
                                     subtitle: "原图", edited: false, tags: ["项目A", "新", "临时"])
            print("行尾 chips 条数 3 → 画 2 个 + 「+1」：\(row.dragURLsForTesting().count == 0 ? "行已建好" : "异常")")

            for f in files {
                try? FileManager.default.removeItem(at: f)
                try? FileManager.default.removeItem(at: History.originalsDirectory.appendingPathComponent(f.lastPathComponent))
                PinRecords.remove(f.lastPathComponent)
            }
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--test-histtag") {
            // 1.11.32 自检：重命名（备份/记录跟着走）、标签存读与筛选、底栏多选摘要
            func swatch(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 120, height: 90))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 120, height: 90).fill(); im.unlockFocus()
                return im
            }
            var keys: [String] = []
            for c in [NSColor.systemTeal, .systemOrange] {
                guard let u = History.add(swatch(c)) else { print("历史写入失败"); NSApp.terminate(nil); return }
                keys.append(u.lastPathComponent)
                usleep(30000)
            }
            let url = History.directory.appendingPathComponent(keys[0])
            History.backupOriginal(key: keys[0])
            PinRecords.setTags(keys[0], ["项目A", "待整理"])
            PinRecords.save(keys[0], origin: NSPoint(x: 5, y: 6), shadow: false,
                            size: NSSize(width: 100, height: 80), edited: false)

            guard let renamed = History.rename(url, toBase: "PRJ-" + (keys[0] as NSString).deletingPathExtension + "-已确认") else {
                print("重命名失败"); NSApp.terminate(nil); return
            }
            print("新名字：\(renamed.lastPathComponent)（应带 PRJ- 前缀与 -已确认 后缀）")
            print("原文件已不在：\(!FileManager.default.fileExists(atPath: url.path))（应为 true）")
            print("原图备份跟过去：\(FileManager.default.fileExists(atPath: History.originalsDirectory.appendingPathComponent(renamed.lastPathComponent).path))（应为 true）")
            print("标签跟过去：\(PinRecords.tags(renamed.lastPathComponent))（应为 [待整理, 项目A]）")
            print("贴图现场跟过去：\(PinRecords.get(renamed.lastPathComponent) != nil)（应为 true）")
            print("改名不清标签（save 不洗掉）：\(PinRecords.tags(renamed.lastPathComponent).count)（应为 2）")

            Settings.historyFilter = 0
            Settings.historySearch = ""
            Settings.historySort = 0
            let p = HistoryPanelController()
            p.apply(filter: .all)
            p.apply(search: "")
            let allCount = p.visibleFiles().count
            p.apply(tag: "项目A")
            print("按标签「项目A」筛：\(p.visibleFiles().count) 条（应为 1，全部 \(allCount) 条）")
            p.apply(tag: "不存在的标签")
            print("筛不存在的标签：\(p.visibleFiles().count) 条（应为 0）")
            p.apply(tag: nil)
            print("退回全部标签：\(p.visibleFiles().count) 条（应 = \(allCount)）")
            print("标签下拉里有它：\(PinRecords.allTags().contains("项目A"))（应为 true）")

            p.selectRow(0, extend: false)
            p.selectRow(1, extend: true)
            print("多选两条底栏：\(p.infoTextForTesting)")

            for k in [renamed.lastPathComponent, keys[1]] {
                try? FileManager.default.removeItem(at: History.directory.appendingPathComponent(k))
                try? FileManager.default.removeItem(at: History.originalsDirectory.appendingPathComponent(k))
                PinRecords.remove(k)
            }
            Settings.historyFilter = 0
            Settings.historySearch = ""
            Settings.historySort = 0
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-histsort") {
            // 1.11.31 自检：五种排序真的按预期排、偏好写进 Settings
            func swatch(_ c: NSColor, _ w: Int, _ h: Int) -> NSImage {
                let im = NSImage(size: NSSize(width: w, height: h))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: w, height: h).fill(); im.unlockFocus()
                return im
            }
            var keys: [String] = []
            // 尺寸差很多，大小排序一眼能看出顺序
            for (c, w, h) in [(NSColor.systemTeal, 40, 30), (NSColor.systemRed, 900, 700), (NSColor.systemBlue, 300, 200)] {
                guard let u = History.add(swatch(c, w, h)) else { print("历史写入失败"); NSApp.terminate(nil); return }
                keys.append(u.lastPathComponent)
                usleep(30000)
            }
            Settings.historyFilter = 0
            Settings.historySearch = ""
            Settings.historySort = 0
            let p = HistoryPanelController()
            p.apply(filter: .all)
            p.apply(search: "")
            let total = p.visibleFiles().count
            let tail = Array(p.visibleFiles().suffix(3))
            func sizes(_ urls: [URL]) -> [Int64] {
                urls.map { Int64((try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
            }
            func times(_ urls: [URL]) -> [Date] {
                urls.map { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
            }

            p.apply(sort: 2)
            let big = sizes(Array(p.visibleFiles().prefix(3)))
            print("大小 大→小：前三条字节 \(big)（应递减）· 顺序正确=\(big[0] >= big[1] && big[1] >= big[2])")
            p.apply(sort: 3)
            let small = sizes(Array(p.visibleFiles().prefix(3)))
            print("大小 小→大：前三条字节 \(small)（应递增）· 顺序正确=\(small[0] <= small[1] && small[1] <= small[2])")
            p.apply(sort: 1)
            let oldT = times(Array(p.visibleFiles().prefix(3)))
            print("时间 旧→新：前三条时间递增=\(oldT[0] <= oldT[1] && oldT[1] <= oldT[2])")
            p.apply(sort: 0)
            let newT = times(Array(p.visibleFiles().prefix(3)))
            print("时间 新→旧：前三条时间递减=\(newT[0] >= newT[1] && newT[1] >= newT[2])")
            p.apply(sort: 4)
            let names = Array(p.visibleFiles().prefix(3)).map { $0.lastPathComponent }
            print("名称：前三条 \(names) · 升序=\(names == names.sorted { $0.localizedStandardCompare($1) == .orderedAscending })")
            print("偏好写进 Settings：\(Settings.historySort)（应为 4）")
            // 新面板沿用排序
            let p2 = HistoryPanelController()
            p2.apply(filter: .all)
            print("新面板沿用排序：\(p2.currentSort)（应为 4），条数 \(p2.visibleFiles().count)（应 = \(total)）")
            Settings.historySort = 0
            for k in keys {
                try? FileManager.default.removeItem(at: History.directory.appendingPathComponent(k))
                PinRecords.remove(k)
            }
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-histpack") {
            // 1.11.30 自检：重新压缩成 JPEG 能变小、历史列表认 jpg、原图备份跟着改名
            // 用真正的随机噪声（PNG 压不动、JPEG 能吃掉），模拟「长截图里一屏照片」的处境
            let w = 1200, h = 800
            let im: NSImage
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                          isPlanar: false, colorSpaceName: .deviceRGB,
                                          bytesPerRow: w * 4, bitsPerPixel: 32),
               let data = rep.bitmapData {
                var seed: UInt64 = 0x9E3779B97F4A7C15
                for i in 0..<(w * h) {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let v = UInt8((seed >> 33) & 0xFF)
                    data[i * 4 + 0] = v
                    data[i * 4 + 1] = UInt8((Int(v) + 70) % 256)
                    data[i * 4 + 2] = UInt8((Int(v) + 140) % 256)
                    data[i * 4 + 3] = 255
                }
                let out = NSImage(size: NSSize(width: w, height: h))
                out.addRepresentation(rep)
                im = out
            } else {
                print("造图失败"); NSApp.terminate(nil); return
            }
            guard let url = History.add(im) else { print("历史写入失败"); NSApp.terminate(nil); return }
            let key = url.lastPathComponent
            let before = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            // 假装这条被标注过：留一份原图备份，看压缩后备份是否跟着改名
            History.backupOriginal(key: key)
            PinRecords.save(key, origin: NSPoint(x: 10, y: 20), shadow: true,
                            size: NSSize(width: 200, height: 120), edited: true)

            guard let r = History.recompress(url, toJPEG: true) else {
                print("压缩失败（可能是没变小）"); NSApp.terminate(nil); return
            }
            let after = (try? r.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            print("压缩前 \(before) 字节 → 压缩后 \(after) 字节，省 \(r.saved)（应 > 0）")
            print("新文件名后缀：\(r.url.pathExtension)（应为 jpg）")
            print("旧 PNG 已删：\(!FileManager.default.fileExists(atPath: url.path))（应为 true）")
            print("历史列表认这张：\(History.files().contains { $0.lastPathComponent == r.url.lastPathComponent })（应为 true）")
            let backupNew = History.originalsDirectory.appendingPathComponent(r.url.lastPathComponent)
            let backupOld = History.originalsDirectory.appendingPathComponent(key)
            print("原图备份跟着改名：\(FileManager.default.fileExists(atPath: backupNew.path) && !FileManager.default.fileExists(atPath: backupOld.path))（应为 true）")
            print("贴图记录跟着改名：\(PinRecords.get(r.url.lastPathComponent) != nil)（应为 true）")

            // 再压一次同文件：已经很小了，JPEG 再压应该也很难更小
            if let again = History.recompress(r.url, toJPEG: true) {
                print("再压一次：又省了 \(again.saved) 字节（能更小就算赚）")
            } else {
                print("再压一次：没变小，保持原样（符合预期）")
            }

            let newKey = r.url.lastPathComponent
            try? FileManager.default.removeItem(at: History.directory.appendingPathComponent(newKey))
            try? FileManager.default.removeItem(at: backupNew)
            PinRecords.remove(newKey)
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-histdrag") {
            // 1.11.29 自检：拖进来（PNG 直接拷 / 其它格式转 PNG）与拖出去的载荷
            func swatch(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 140, height: 100))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 140, height: 100).fill(); im.unlockFocus()
                return im
            }
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("snipspot-drop-test")
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            let pngURL = tmp.appendingPathComponent("drop-a.png")
            let tiffURL = tmp.appendingPathComponent("drop-b.tiff")
            if let cg = swatch(.systemGreen).cgImage(forProposedRect: nil, context: nil, hints: nil),
               let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                try? data.write(to: pngURL)
            }
            if let cg = swatch(.systemPurple).cgImage(forProposedRect: nil, context: nil, hints: nil),
               let data = NSBitmapImageRep(cgImage: cg).representation(using: .tiff, properties: [:]) {
                try? data.write(to: tiffURL)
            }
            let before = History.files().count
            let n = History.importFiles([pngURL, tiffURL])
            print("拖入 2 个文件：成功 \(n) 个（应为 2）")
            let after = History.files()
            print("历史条数：\(before) → \(after.count)（应 +2）")
            let fresh = after.prefix(2)
            let dims = fresh.compactMap { CaptureThumbnail.load(url: $0).map { "\($0.width)×\($0.height)" } }
            // lockFocus 在 Retina 上是 2 倍像素，所以源 140×100 会读成 280×200，尺寸走的是同一套解码
            print("新进来两张开出来：\(dims.joined(separator: " / "))（源 140×100，Retina 下 2 倍像素属正常）")
            print("非 PNG 已转成 PNG：\(fresh.allSatisfy { $0.pathExtension == "png" })（应为 true）")

            // 拖出去的载荷：只点一行带 1 个，选中两行带 2 个
            Settings.historyFilter = 0
            Settings.historySearch = ""
            let panel = HistoryPanelController()
            panel.apply(filter: .all)
            panel.selectRow(0, extend: false)
            print("拖单行：\(panel.dragFilesForTesting(rowIndex: 0).count) 个（应为 1）")
            panel.selectRow(1, extend: true)
            print("连选两行后拖：\(panel.dragFilesForTesting(rowIndex: 0).count) 个（应为 2）")
            panel.selectRow(0, extend: false)
            print("点到未选中的行再拖：\(panel.dragFilesForTesting(rowIndex: 1).count) 个（应为 1）")

            for k in fresh.map({ $0.lastPathComponent }) {
                try? FileManager.default.removeItem(at: History.directory.appendingPathComponent(k))
            }
            try? FileManager.default.removeItem(at: tmp)
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-histsel") {
            // 1.11.28 自检：删完光标落在原位置、⌘单击切换、反选、底栏「已选 N 条」
            func swatch(_ c: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 120, height: 90))
                im.lockFocus(); c.setFill()
                NSRect(x: 0, y: 0, width: 120, height: 90).fill(); im.unlockFocus()
                return im
            }
            var keys: [String] = []
            for c in [NSColor.systemTeal, .systemRed, .systemBlue] {
                guard let u = History.add(swatch(c)) else { print("历史写入失败"); NSApp.terminate(nil); return }
                keys.append(u.lastPathComponent)
                usleep(15000)
            }
            Settings.historyFilter = 0
            Settings.historySearch = ""
            let p = HistoryPanelController()
            p.apply(filter: .all)
            p.apply(search: "")
            let total = p.visibleFiles().count
            // 就选倒数第二条（确保后面还有一条可以「落到」）
            let start = max(0, total - 2)
            p.selectRow(start, extend: false)
            print("选中第 \(start) 行：\(p.selectedURLs().count) 条（应为 1）")
            p.deleteSelectedForTesting()
            print("删完后光标位=\(p.focusIndex)（应为 \(min(start, total - 2))）· 选中 \(p.selectedURLs().count) 条（应为 1）")
            // ⌘单击：先取消这一行 → 0 条；再点回来 → 1 条
            p.toggleRowForTesting(p.focusIndex)
            print("⌘单击再点一次（取消）：\(p.selectedURLs().count) 条（应为 0）")
            p.toggleRowForTesting(p.focusIndex)
            print("⌘单击点回来：\(p.selectedURLs().count) 条（应为 1）")
            p.invertForTesting()
            print("反选：\(p.selectedURLs().count) 条（应为 \(max(0, p.visibleFiles().count - 1))）")
            p.selectRow(0, extend: false)
            p.toggleRowForTesting(1)
            print("多选后底栏：\(p.infoTextForTesting)")
            for k in Set(keys) {
                try? FileManager.default.removeItem(at: History.directory.appendingPathComponent(k))
                try? FileManager.default.removeItem(at: History.originalsDirectory.appendingPathComponent(k))
                PinRecords.remove(k)
            }
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-histpanel") {
            // 1.11.24 自检：历史面板的筛选 / 删单条 / 孤立备份识别
            func swatch(_ color: NSColor) -> NSImage {
                let im = NSImage(size: NSSize(width: 120, height: 80))
                im.lockFocus(); color.setFill()
                NSRect(x: 0, y: 0, width: 120, height: 80).fill(); im.unlockFocus()
                return im
            }
            guard let a = History.add(swatch(.systemTeal)),
                  let b = History.add(swatch(.systemRed)),
                  let c = History.add(swatch(.systemBlue)) else {
                print("历史写入失败"); NSApp.terminate(nil); return
            }
            let ka = a.lastPathComponent, kb = b.lastPathComponent, kc = c.lastPathComponent
            // b 当作「标注过」：备份 + ✎
            History.backupOriginal(key: kb)
            PinRecords.save(kb, origin: NSPoint(x: 300, y: 400), shadow: true,
                            size: NSSize(width: 120, height: 80), edited: true)
            let panel = HistoryPanelController()
            panel.apply(filter: .all)
            let allKeys = Set(panel.visibleFiles().map { $0.lastPathComponent })
            panel.apply(filter: .edited)
            let editedKeys = Set(panel.visibleFiles().map { $0.lastPathComponent })
            panel.apply(filter: .original)
            let originalKeys = Set(panel.visibleFiles().map { $0.lastPathComponent })
            print("全部 含三条：\(allKeys.contains(ka) && allKeys.contains(kb) && allKeys.contains(kc))")
            print("已标注筛选：只有 b 一个 → \(editedKeys == [kb])")
            print("原图筛选：含 a/c、不含 b → \(originalKeys.contains(ka) && originalKeys.contains(kc) && !originalKeys.contains(kb))")
            // 删单条：a 删除后文件、记录都该消失
            let before = History.count()
            _ = History.delete(ka)
            // 连选：先选第 0 行，再按住 shift 选第 2 行，应当三行全选（此时共 3 条）
            panel.apply(filter: .all)
            panel.apply(search: "")
            panel.selectRow(0, extend: false)
            panel.selectRow(2, extend: true)
            print("shift 连选：\(panel.selectedURLs().count) 条（应为 3）")
            // 搜索：按 c 的文件名片段过滤，只应剩它自己
            let frag = String(kc.dropFirst(9).prefix(9))   // 日期时间那段
            panel.apply(search: frag)
            let hit = panel.visibleFiles().map { $0.lastPathComponent }
            print("搜索「\(frag)」命中 \(hit.count) 条，含 c：\(hit.contains(kc))，含 a：\(hit.contains(ka))")
            panel.apply(search: "不可能存在的词")
            print("搜不到时列表为空：\(panel.visibleFiles().isEmpty)")
            panel.apply(search: "")
            // 导出：同一张导两次，第二次应自动加 -1
            let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("snipspot-export-test", isDirectory: true)
            try? FileManager.default.removeItem(at: outDir)
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let n1 = panel.export([c], to: outDir)
            let n2 = panel.export([c], to: outDir)
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: outDir.path)) ?? []).sorted()
            print("导出两次：成功 \(n1)+\(n2)，目录里 \(names.count) 个文件（应为 2，第二个带 -1）")
            print("目录内容：\(names.joined(separator: " | "))")
            // 复制：多张走文件列表
            let okCopy = panel.copyToPasteboard([c, b])
            let types = NSPasteboard.general.types?.map { $0.rawValue } ?? []
            let urlsOnPasteboard = NSPasteboard.general.readObjects(forClasses: [NSURL.self],
                                                                   options: nil) as? [URL] ?? []
            print("复制多张：\(okCopy)，剪贴板文件数 \(urlsOnPasteboard.count)（应为 2），类型含 fileURL：\(types.contains("public.file-url"))")
            let okOne = panel.copyToPasteboard([c])
            print("复制单张：\(okOne)，剪贴板有图：\(NSPasteboard.general.canReadObject(forClasses: [NSImage.self], options: nil))")
            try? FileManager.default.removeItem(at: outDir)
            print("删除单条：\(before) → \(History.count())（应少 1）")
            print("删掉的文件还在：\(FileManager.default.fileExists(atPath: a.path))（应为 false）")
            print("删掉的记录还在：\(PinRecords.get(ka) != nil)（应为 false）")
            // 孤立备份识别 + 强制清理
            let orphan = History.originalsDirectory.appendingPathComponent("孤零零.png")
            try? FileManager.default.copyItem(at: c, to: orphan)
            print("孤立备份识别：\(History.orphanBackups().count) 份（应为 1）")
            History.pruneOriginalsForced(existing: Set(History.files().map { $0.lastPathComponent }))
            print("强制清理后：\(History.orphanBackups().count) 份（应为 0），b 的备份还在：\(FileManager.default.fileExists(atPath: History.originalsDirectory.appendingPathComponent(kb).path))")
            // 收尾
            for k in [kb, kc] {
                try? FileManager.default.removeItem(at: History.directory.appendingPathComponent(k))
                try? FileManager.default.removeItem(at: History.originalsDirectory.appendingPathComponent(k))
                PinRecords.remove(k)
            }
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-promote") {
            // 1.11.23 自检：用原图替换历史 → 历史变回原图像素、备份被吃掉、✎ 消失；
            // keepOriginals=true 时裁剪不再删备份
            func sample(_ url: URL) -> String {
                guard let im = NSImage(contentsOf: url),
                      let cg = im.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let c = NSBitmapImageRep(cgImage: cg).colorAt(x: 60, y: 40) else { return "读取失败" }
                return String(format: "r=%.2f g=%.2f b=%.2f", c.redComponent, c.greenComponent, c.blueComponent)
            }
            let teal = NSImage(size: NSSize(width: 200, height: 140))
            teal.lockFocus(); NSColor.systemTeal.setFill()
            NSRect(x: 0, y: 0, width: 200, height: 140).fill(); teal.unlockFocus()
            guard let url = History.add(teal) else { print("历史写入失败"); NSApp.terminate(nil); return }
            let key = url.lastPathComponent
            History.backupOriginal(key: key)
            let backup = History.originalsDirectory.appendingPathComponent(key)
            let red = NSImage(size: NSSize(width: 200, height: 140))
            red.lockFocus(); NSColor.systemRed.setFill()
            NSRect(x: 0, y: 0, width: 200, height: 140).fill(); red.unlockFocus()
            History.replace(red, at: key)
            PinRecords.save(key, origin: NSPoint(x: 400, y: 500), shadow: true,
                            size: NSSize(width: 200, height: 140), edited: true)
            print("替换前历史像素：\(sample(url))（应为红）")
            print("替换前 ✎：\(PinRecords.get(key)?.edited == true)")
            print("备份存在：\(FileManager.default.fileExists(atPath: backup.path))")
            let item = NSMenuItem(title: "用原图替换", action: nil, keyEquivalent: "")
            item.representedObject = url
            self.replaceWithOriginal(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                print("替换后历史像素：\(sample(url))（应为青绿 teal）")
                print("替换后 ✎：\(PinRecords.get(key)?.edited == true)")
                print("备份还在：\(FileManager.default.fileExists(atPath: backup.path))（应为 false）")
                // 保留策略：keepOriginals=true 时裁剪不该动备份
                let keepBackup = History.originalsDirectory.appendingPathComponent("keep-test.png")
                try? FileManager.default.copyItem(at: url, to: keepBackup)
                let old = Settings.keepOriginals
                Settings.keepOriginals = true
                History.pruneOriginals(existing: [])
                let keptWhenOn = FileManager.default.fileExists(atPath: keepBackup.path)
                Settings.keepOriginals = false
                print("keepOriginals=true 时未被裁剪：\(keptWhenOn)（应为 true）")
                try? FileManager.default.removeItem(at: keepBackup)
                for w in PinWindow.all { w.close() }
                try? FileManager.default.removeItem(at: url)
                PinRecords.remove(key)
                Settings.keepOriginals = old
                print("结束")
                fflush(stdout)
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-recentmark") {
            // 1.11.21 自检：标注过的图在「最近捕获」里带 ✎ 记号，没标注的不带
            let img = NSImage(size: NSSize(width: 200, height: 140))
            img.lockFocus(); NSColor.systemTeal.setFill()
            NSRect(x: 0, y: 0, width: 200, height: 140).fill(); img.unlockFocus()
            guard let url = History.add(img) else { print("历史写入失败"); NSApp.terminate(nil); return }
            let key = url.lastPathComponent
            PinManager.pin(image: img, at: NSPoint(x: 500, y: 600), screen: NSScreen.main!, history: url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let pin = PinWindow.all.last else { print("没贴出来"); NSApp.terminate(nil); return }
                pin.close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.refreshRecentMenu()
                    let before = self.recentMenu.items.first?.title ?? "无"
                    print("标注前首条：\(before)")
                    _ = PinManager.pinRecent(url)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        guard let pin2 = PinWindow.all.last else { print("重贴失败"); NSApp.terminate(nil); return }
                        let red = NSImage(size: NSSize(width: 200, height: 140))
                        red.lockFocus(); NSColor.systemRed.setFill()
                        NSRect(x: 0, y: 0, width: 200, height: 140).fill(); red.unlockFocus()
                        pin2.setImage(red, reason: "自检标注")
                        pin2.close()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            self.refreshRecentMenu()
                            print("标注后首条：\(self.recentMenu.items.first?.title ?? "无")")
                            print("记录 edited=\(String(describing: PinRecords.get(key)?.edited))")
                            for w in PinWindow.all { w.close() }
                            try? FileManager.default.removeItem(at: url)
                            try? FileManager.default.removeItem(
                                at: History.originalsDirectory.appendingPathComponent(key))
                            PinRecords.remove(key)
                            print("结束")
                            fflush(stdout)
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-savedir") {
            // 1.11.20 自检：保存目录记忆的三种情形
            let fallback = URL(fileURLWithPath: "/tmp")
            let keepRemember = Settings.rememberSaveDir
            let keepLast = Settings.lastSaveDir
            defer {
                Settings.rememberSaveDir = keepRemember
                Settings.lastSaveDir = keepLast
            }
            func probe(_ label: String) {
                let panel = NSSavePanel()
                SaveDir.apply(to: panel, fallback: fallback)
                print("\(label) → \(panel.directoryURL?.path ?? "nil")")
            }
            Settings.rememberSaveDir = true
            Settings.lastSaveDir = NSHomeDirectory() + "/Documents"
            probe("记住开 + 目录存在")
            Settings.lastSaveDir = "/Volumes/不存在的盘/xxx"
            probe("记住开 + 目录不存在（应回落 fallback）")
            Settings.lastSaveDir = NSHomeDirectory() + "/Documents"
            Settings.rememberSaveDir = false
            probe("记住关（应回落 fallback）")
            SaveDir.note(URL(fileURLWithPath: NSHomeDirectory() + "/Documents/a.png"))
            Settings.rememberSaveDir = true
            print("note 后 lastSaveDir=\(Settings.lastSaveDir ?? "nil")")
            print("结束")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--test-pinwriteback") {
            // 1.11.20 自检：贴图上编辑 → 历史文件应被覆盖成编辑后的画面，重新贴回也是新画面
            let img = NSImage(size: NSSize(width: 240, height: 160))
            img.lockFocus()
            NSColor.systemGray.setFill()
            NSRect(x: 0, y: 0, width: 240, height: 160).fill()
            img.unlockFocus()
            guard let url = History.add(img) else { print("历史写入失败"); NSApp.terminate(nil); return }
            let key = url.lastPathComponent
            func sample(_ u: URL) -> String {
                guard let im = NSImage(contentsOf: u),
                      let cg = im.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let c = NSBitmapImageRep(cgImage: cg).colorAt(x: 120, y: 80) else { return "读取失败" }
                return String(format: "r=%.2f g=%.2f b=%.2f", c.redComponent, c.greenComponent, c.blueComponent)
            }
            print("编辑前历史中心像素：\(sample(url))")
            PinManager.pin(image: img, at: NSPoint(x: 400, y: 500), screen: NSScreen.main!, history: url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let pin = PinWindow.all.last else { print("没贴出来"); NSApp.terminate(nil); return }
                let edited = NSImage(size: NSSize(width: 240, height: 160))
                edited.lockFocus()
                NSColor.systemRed.setFill()
                NSRect(x: 0, y: 0, width: 240, height: 160).fill()
                edited.unlockFocus()
                pin.setImage(edited, reason: "自检模拟编辑")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let after = History.directory.appendingPathComponent(key)
                    print("编辑后历史中心像素：\(sample(after))")
                    let backup = History.originalsDirectory.appendingPathComponent(key)
                    print("原图备份中心像素：\(sample(backup))（应为灰色）")
                    pin.close()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        _ = PinManager.pinRecent(url)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            if let p = PinWindow.all.last {
                                let c = p.image.representations.first
                                print("重新贴回：\(Int(p.frame.width))×\(Int(p.frame.height)) rep=\(c?.pixelsWide ?? 0)×\(c?.pixelsHigh ?? 0)")
                            } else { print("重新贴回失败") }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                for w in PinWindow.all { w.close() }
                                try? FileManager.default.removeItem(at: url)
                                try? FileManager.default.removeItem(
                                    at: History.originalsDirectory.appendingPathComponent(key))
                                PinRecords.remove(key)
                                print("结束")
                                NSApp.terminate(nil)
                            }
                        }
                    }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-repinsize") {
            // 1.11.19 自检：只缩放、不拖动，关掉再贴回，尺寸应原样复原
            let img = NSImage(size: NSSize(width: 300, height: 180))
            img.lockFocus()
            NSColor.systemIndigo.setFill()
            NSRect(x: 0, y: 0, width: 300, height: 180).fill()
            img.unlockFocus()
            guard let url = History.add(img) else { print("历史写入失败"); NSApp.terminate(nil); return }
            PinManager.pin(image: img, at: NSPoint(x: 320, y: 520), screen: NSScreen.main!, history: url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let pin = PinWindow.all.last else { print("没贴出来"); NSApp.terminate(nil); return }
                print("原始 frame=\(pin.frame) 实测 \(pin.displayPercent)%")
                pin.debugZoom(1.6)                       // 只缩放，不换位置
                print("放大后 frame=\(pin.frame) 实测 \(pin.displayPercent)%")
                pin.close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    let rec = PinRecords.get(url.lastPathComponent)
                    print("记录 w/h=\(String(describing: rec?.w))/\(String(describing: rec?.h))")
                    _ = PinManager.pinRecent(url)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        if let p = PinWindow.all.last {
                            print("重新贴回 frame=\(p.frame) 实测 \(p.displayPercent)%")
                        } else { print("重新贴回失败") }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            for w in PinWindow.all { w.close() }
                            try? FileManager.default.removeItem(at: url)
                            PinRecords.remove(url.lastPathComponent)
                            print("结束")
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-repin") {
            // 1) 造图入历史 2) 贴在 (320,520)、关掉阴影 3) 关闭 4) 按「最近捕获」重新贴回 5) 核对
            let img = NSImage(size: NSSize(width: 300, height: 180))
            img.lockFocus()
            NSColor.systemTeal.setFill()
            NSRect(x: 0, y: 0, width: 300, height: 180).fill()
            NSColor.white.setFill()
            NSRect(x: 10, y: 10, width: 60, height: 40).fill()   // 当作"标注"，验证保留
            img.unlockFocus()
            guard let url = History.add(img) else { print("历史写入失败"); NSApp.terminate(nil); return }
            print("历史文件：\(url.lastPathComponent)")
            PinManager.pin(image: img, at: NSPoint(x: 320, y: 520), screen: NSScreen.main!, history: url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let pin = PinWindow.all.last else { print("没贴出来"); NSApp.terminate(nil); return }
                pin.setFrameOrigin(NSPoint(x: 360, y: 470))     // 假装用户拖过
                pin.debugZoom(1.6)                              // 假装用户缩放过
                pin.showsShadow = false
                pin.close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    let rec = PinRecords.get(url.lastPathComponent)
                    print("记录：\(String(describing: rec))")
                    let ok = PinManager.pinRecent(url)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        if let p = PinWindow.all.last {
                            print("重新贴回：成功=\(ok) frame=\(p.frame) 阴影=\(p.showsShadow) 尺寸=\(p.image.size)")
                        } else {
                            print("重新贴回失败")
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            for w in PinWindow.all { w.close() }
                            // 清掉测试留下的历史与记录
                            try? FileManager.default.removeItem(at: url)
                            PinRecords.remove(url.lastPathComponent)
                            print("结束")
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-pinshadow") {
            // 贴一张纯白图，3 秒后走菜单同一条路径关掉阴影，方便外部截图前后对比
            let img = NSImage(size: NSSize(width: 420, height: 120))
            img.lockFocus()
            NSColor.systemRed.setFill()
            NSRect(x: 0, y: 0, width: 420, height: 120).fill()
            img.unlockFocus()
            PinManager.pin(image: img, at: NSPoint(x: 400, y: 480), screen: NSScreen.main!)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                print("初始：全局=\(Settings.pinShadow) 贴图=\(PinWindow.all.first?.showsShadow ?? false) hasShadow=\(PinWindow.all.first?.hasShadow ?? false)")
                if let v = PinWindow.all.first?.contentView as? PinView {
                    let items = v.buildContextMenu().items.map { "\($0.isSeparatorItem ? "---" : $0.title)[\($0.state == .on ? "✓" : " ")]" }
                    print("右键菜单：" + items.joined(separator: " | "))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                // 走单张图的那条路径（右键菜单同款），不动全局设置
                PinWindow.all.first?.showsShadow = false
                print("关阴影后：全局=\(Settings.pinShadow) 贴图=\(PinWindow.all.first?.showsShadow ?? false) hasShadow=\(PinWindow.all.first?.hasShadow ?? false)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
                for w in PinWindow.all { w.close() }
                print("结束")
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--test-pinui") {
            let img = NSImage(size: NSSize(width: 300, height: 160))
            PinManager.pin(image: img, at: NSPoint(x: 400, y: 400), screen: NSScreen.main!)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let w = PinWindow.all.first,
                      let view = w.contentView as? PinView else { print("没有贴图窗口"); NSApp.terminate(nil); return }
                print("贴图窗口数=\(PinWindow.all.count) 提示窗数=\(Toast.debugWindowCount)")
                let ev = NSEvent.mouseEvent(with: .leftMouseDown,
                                            location: NSPoint(x: 20, y: 20),
                                            modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: w.windowNumber,
                                            context: nil,
                                            eventNumber: 0,
                                            clickCount: 2,
                                            pressure: 1)
                if let ev { view.mouseDown(with: ev) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    print("双击后贴图窗口数=\(PinWindow.all.count)（应为 0）")
                    Settings.hintsEnabled = false
                    Toast.show("这条不该出现")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        print("关闭提示开关后，新建提示窗=\(Toast.debugWindowCount)（应为 0）")
                        Settings.hintsEnabled = true
                        print("进程存活")
                        NSApp.terminate(nil)
                    }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--test-pinpos") {
            CaptureController.shared.startDemo(editMode: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard let v = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first,
                      let screen = v.window?.screen else { print("没有覆盖层窗口"); NSApp.terminate(nil); return }
                let r = NSRect(x: 300, y: 260, width: 420, height: 300)
                v.debugSelect(r)
                let expect = NSPoint(x: screen.frame.minX + r.minX, y: screen.frame.maxY - r.maxY)
                print("选区(flipped)=\(r) screen=\(screen.frame)")
                print("期望贴图原点=\(expect) 尺寸=\(r.size)")
                v.debugPin()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    for w in PinWindow.all {
                        print("实际贴图 frame=\(w.frame)")
                        let dx = w.frame.origin.x - expect.x, dy = w.frame.origin.y - expect.y
                        print(dx == 0 && dy == 0 ? "位置一致 ✅" : "位置偏差 dx=\(dx) dy=\(dy) ❌")
                    }
                    print("提示开关=\(Settings.hintsEnabled) 首次提示已用=\(Settings.shownPinDoubleClickTip)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        for w in PinWindow.all { w.close() }
                        print("关闭贴图后进程存活")
                        NSApp.terminate(nil)
                    }
                }
            }
            return
        }
        if CommandLine.arguments.contains("--selftest") {
            CaptureController.shared.selfTest()
        } else if CommandLine.arguments.contains("--demo") {
            CaptureController.shared.startDemo(editMode: false)
        } else if CommandLine.arguments.contains("--test-movehandle") {
            CaptureController.shared.startDemo(editMode: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                guard let ov = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first else {
                    print("没有覆盖层"); NSApp.terminate(nil); return
                }
                print("起始选区=\(ov.debugSelRect) 抓手=\(ov.debugPillRect)")
                let pill = ov.debugPillRect
                ov.debugSyntheticDrag(from: NSPoint(x: pill.midX, y: pill.midY),
                                      to: NSPoint(x: pill.midX - 120, y: pill.midY + 70))
                print("拖动后选区=\(ov.debugSelRect)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    Self.shot("/tmp/mv_after.png")
                    // 右下角把手拉伸
                    let r = ov.debugSelRect
                    ov.debugSyntheticDrag(from: NSPoint(x: r.maxX, y: r.maxY),
                                          to: NSPoint(x: r.maxX - 80, y: r.maxY - 60))
                    print("拉伸后选区=\(ov.debugSelRect)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        Self.shot("/tmp/rs_after.png")
                        ov.debugPressSpace()
                        print("空格后 toolbarHidden=\(ov.debugToolbarHidden)")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            Self.shot("/tmp/sp_hidden.png")
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
            return
        } else if CommandLine.arguments.contains("--test-hiddendrag") {
            CaptureController.shared.startDemo(editMode: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                guard let ov = NSApp.windows.compactMap({ $0.contentView as? OverlayView }).first else {
                    print("没有覆盖层"); NSApp.terminate(nil); return
                }
                let before = ov.debugSelRect
                let n0 = ov.debugAnnCount
                ov.debugPressSpace()
                print("空格后 hidden=\(ov.debugToolbarHidden) frozen=\(ov.debugFrozen)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    let c = NSPoint(x: before.midX, y: before.midY)
                    ov.debugSyntheticDrag(from: c, to: NSPoint(x: c.x - 140, y: c.y + 90))
                    let after = ov.debugSelRect
                    print("拖动: 前=\(before) 后=\(after) 位移=(\(after.minX - before.minX), \(after.minY - before.minY))")
                    print("标注数 拖动前=\(n0) 拖动后=\(ov.debugAnnCount)（应该相等，说明隐藏后画不出东西）")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        Self.shot("/tmp/hd_drag.png")
                        ov.debugPressSpace()
                        print("再按空格 hidden=\(ov.debugToolbarHidden) frozen=\(ov.debugFrozen) 标注=\(ov.debugAnnCount)")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            Self.shot("/tmp/hd_back.png")
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
            return
        } else if CommandLine.arguments.contains("--demo-edit") {
            CaptureController.shared.startDemo(editMode: true)
        } else if CommandLine.arguments.contains("--test-number") {
            CaptureController.shared.startDemo(editMode: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                CaptureController.shared.overlayView?.debugNumbers()
            }
        } else if CommandLine.arguments.contains("--open-settings") {
            let i = CommandLine.arguments.firstIndex(of: "--open-settings") ?? 0
            var tab = 0
            if i + 1 < CommandLine.arguments.count, let n = Int(CommandLine.arguments[i + 1]) { tab = n }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                SettingsWindowController.show()
                SettingsWindowController.shared.debugSelectTab(tab)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        CaptureController.shared.cancel()
        HotKeyCenter.shared.unregisterAll()
        if let item = statusItem {
            item.menu = nil
            NSStatusBar.system.removeStatusItem(item)
        }
        statusItem = nil
        for w in PinWindow.all { w.orderOut(nil) }
        PinWindow.all.removeAll()
    }

    // MARK: - 菜单

    private func keyEquivalent(_ scalar: UInt32, _ mask: NSEvent.ModifierFlags) -> (String, NSEvent.ModifierFlags) {
        (String(UnicodeScalar(scalar)!), mask)
    }

    @discardableResult
    private func addItem(_ menu: NSMenu, _ title: String, _ id: String,
                         _ action: Selector,
                         fn: (String, NSEvent.ModifierFlags)? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let (eq, mask) = fn {
            item.keyEquivalent = eq
            item.keyEquivalentModifierMask = mask
        }
        menu.addItem(item)
        menuRefs[id] = item
        return item
    }

    private func buildMenu() {
        // 重建前先把旧菜单里的子菜单摘下来，否则 NSMenuItem.setSubmenu 会抛
        // “Menu to be set as submenu is already a submenu of some menu.”
        if let old = statusItem.menu {
            for item in old.items { item.submenu = nil }
            statusItem.menu = nil
        }
        let menu = NSMenu()
        menuRefs.removeAll()

        for (i, section) in MenuCatalog.sections.enumerated() {
            let visible = section.items.filter { Settings.isMenuVisible($0.id) }
            if visible.isEmpty { continue }
            if i > 0, menu.items.count > 0 { menu.addItem(.separator()) }
            for item in visible { addMenuEntry(menu, item.id) }
        }
        menu.addItem(.separator())
        addItem(menu, "设置…", "settings", #selector(openSettings),
                fn: keyEquivalent(UInt32(Character(",").asciiValue!), [.command]))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        menu.delegate = self
        statusItem.menu = menu
    }

    /// 按 id 建一条菜单项（顺序由 MenuCatalog 决定）
    private func addMenuEntry(_ menu: NSMenu, _ id: String) {
        switch id {
        case "shot":
            addItem(menu, "截屏", "shot", #selector(takeShot),
                    fn: keyEquivalent(UInt32(NSF1FunctionKey), []))
        case "autocopy":
            addItem(menu, "截屏并自动复制", "autocopy", #selector(takeShotAndCopy),
                    fn: keyEquivalent(UInt32(NSF1FunctionKey), .command))
        case "quicksave":
            addItem(menu, "自定义截屏", "quicksave", #selector(quickSave),
                    fn: keyEquivalent(UInt32(NSF1FunctionKey), .shift))
        case "ocr":
            addItem(menu, "捕获 OCR & QR", "ocr", #selector(ocrCapture),
                    fn: keyEquivalent(UInt32(Character("t").asciiValue!), [.command, .shift]))
        case "quad":
            addItem(menu, "四点透视校正…", "quad", #selector(perspectiveCapture),
                    fn: keyEquivalent(UInt32(Character("p").asciiValue!), [.command, .shift]))
        case "lastregion":
            addItem(menu, "捕获上次区域", "lastregion", #selector(captureLast),
                    fn: keyEquivalent(UInt32(NSF1FunctionKey), .option))
        case "scroll":
            addItem(menu, "滚动捕获…", "scroll", #selector(scrollCapture))
        case "scrollax":
            addItem(menu, ScrollSession.accessibilityGranted
                        ? "辅助功能权限：已开启（自动滚动可用）"
                        : "开启辅助功能权限（自动滚动需要）…",
                    "scrollax", #selector(openAccessibility))
        case "delay":
            buildDelayMenu()
            let delayItem = NSMenuItem(title: "延时捕获 / 滚动捕获延时", action: nil, keyEquivalent: "")
            delayItem.submenu = delayMenu
            menu.addItem(delayItem)
            menuRefs["delay"] = delayItem
        case "recordregion":
            addItem(menu, "录制区域", "recordregion", #selector(recordRegion),
                    fn: keyEquivalent(UInt32(Character("r").asciiValue!), [.command, .shift]))
        case "recordscreen":
            addItem(menu, "录制屏幕", "recordscreen", #selector(recordScreen))
        case "openvideo":
            addItem(menu, "打开视频…", "openvideo", #selector(openVideo))
        case "pin":
            addItem(menu, "贴图", "pin", #selector(pinClipboard),
                    fn: keyEquivalent(UInt32(NSF3FunctionKey), []))
        case "togglepins":
            addItem(menu, pinToggleTitle, "togglepins", #selector(togglePins),
                    fn: keyEquivalent(UInt32(NSF3FunctionKey), .shift))
        case "switchgroup":
            rebuildPinGroupMenu()
            let groupItem = NSMenuItem(title: groupSwitchTitle, action: nil, keyEquivalent: "")
            groupItem.submenu = pinGroupMenu
            menu.addItem(groupItem)
            menuRefs["switchgroup"] = groupItem
        case "clearhistory":
            addItem(menu, historyMenuTitle(), "clearhistory", #selector(clearHistory))
            addItem(menu, "按大小排，看看谁最占地方", "historybysize", #selector(openHistoryBySize))
            addItem(menu, "现在清理一次…", "prunnow", #selector(pruneNow))
            let pruneInfo = NSMenuItem(title: AutoPrune.summary, action: nil, keyEquivalent: "")
            pruneInfo.isEnabled = false
            menu.addItem(pruneInfo)
        case "recent":
            let recentItem = NSMenuItem(title: "最近捕获", action: nil, keyEquivalent: "")
            recentItem.submenu = recentMenu
            menu.addItem(recentItem)
            menuRefs["recent"] = recentItem
        case "disablehotkeys":
            let disable = addItem(menu, "禁用快捷键", "disablehotkeys", #selector(toggleHotKeys))
            disable.state = hotKeysEnabled ? .off : .on
        case "hints":
            addItem(menu, "显示屏幕提示", "hints", #selector(toggleHints))
        case "pinshadow":
            let pinShadowItem = addItem(menu, "贴图带阴影", "pinshadow", #selector(togglePinShadow))
            pinShadowItem.state = Settings.pinShadow ? .on : .off
        case "recentcount":
            addItem(menu, "最近捕获数量…", "recentcount", #selector(configureRecentCount))
        case "stdfn":
            addItem(menu, "把 F1/F3 设为标准功能键…", "stdfn", #selector(setStandardFunctionKeys))
        case "diag":
            addItem(menu, "快捷键诊断…", "diag", #selector(showDiagnostics))
        case "selfcheck":
            addItem(menu, "自检…", "selfcheck", #selector(showSelfCheck))
        case "perm":
            addItem(menu, "检查屏幕录制权限…", "perm", #selector(checkPermission))
        case "checkupdate":
            addItem(menu, "检查更新…", "checkupdate", #selector(checkForUpdates))
        case "updatesettings":
            addItem(menu, "更新设置…", "updatesettings", #selector(showUpdateSettings))
        case "about":
            addItem(menu, "关于 SnipSpot", "about", #selector(showAbout))
        default:
            break
        }
    }

    private func buildDelayMenu() {
        delayMenu = NSMenu()
        let delayHint = NSMenuItem(title: "截屏前的等待时间；滚动捕获框完也按这个时间倒计时", action: nil, keyEquivalent: "")
        delayHint.isEnabled = false
        delayHint.tag = -1
        delayMenu.addItem(delayHint)
        delayMenu.addItem(.separator())
        for secs in [0, 3, 5, 10, 30] {
            let it = NSMenuItem(title: secs == 0 ? "无" : "\(secs) 秒",
                                action: #selector(setDelay(_:)), keyEquivalent: "")
            it.target = self
            it.tag = secs
            it.state = (secs == Settings.captureDelay) ? .on : .off
            delayMenu.addItem(it)
        }
    }

    /// 调试用：把「贴图组」子菜单的实际条目 / 勾选 / 置灰状态吐成文字
    func debugDumpPinGroupMenu() -> [String] {
        rebuildPinGroupMenu()
        var out = ["标题：" + groupSwitchTitle]
        for it in pinGroupMenu.items {
            if it.isSeparatorItem { out.append("——"); continue }
            out.append("\(it.title) | 勾选=\(it.state == .on) | 可用=\(it.isEnabled)")
        }
        return out
    }

    private var pinToggleTitle: String {
        PinManager.pinsHidden ? "显示所有贴图" : "隐藏所有贴图"
    }

    private var groupSwitchTitle: String {
        let g = PinManager.currentGroup
        return "贴图组（第 \(g + 1) 组 · \(PinManager.pinCount(inGroup: g)) 张）"
    }

    /// 贴图组子菜单：两组各几张、当前组打勾、空组置灰；点一条直接切过去（对应 win 0.13.8）
    private func rebuildPinGroupMenu() {
        pinGroupMenu.removeAllItems()
        let current = PinManager.currentGroup
        for g in 0..<PinManager.groupCount {
            let n = PinManager.pinCount(inGroup: g)
            let title = "第 \(g + 1) 组 · \(n) 张" + (g == current ? "（当前）" : "")
            let it = NSMenuItem(title: title, action: #selector(setPinGroup(_:)), keyEquivalent: "")
            it.target = self
            it.tag = g
            it.state = (g == current) ? .on : .off
            it.isEnabled = (n > 0 || g == current)
            pinGroupMenu.addItem(it)
        }
        pinGroupMenu.addItem(.separator())
        let next = (current + 1) % PinManager.groupCount
        let sw = NSMenuItem(title: "切换到另一组（第 \(next + 1) 组）",
                            action: #selector(switchPinGroup), keyEquivalent: "")
        sw.target = self
        pinGroupMenu.addItem(sw)
        let hint = NSMenuItem(title: "在贴图上右键 → 移到另一组", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        pinGroupMenu.addItem(hint)
    }

    @objc private func setPinGroup(_ sender: NSMenuItem) {
        let g = sender.tag
        Log.write("动作：切到第 \(g + 1) 贴图组")
        PinManager.switchTo(group: g)
        refreshMenu()
    }

    private func refreshMenu() {
        menuRefs["togglepins"]?.title = pinToggleTitle
        menuRefs["switchgroup"]?.title = groupSwitchTitle
        if menuRefs["switchgroup"] != nil { rebuildPinGroupMenu() }
        menuRefs["clearhistory"]?.title = historyMenuTitle()
        menuRefs["disablehotkeys"]?.state = hotKeysEnabled ? .off : .on
        menuRefs["hints"]?.state = Settings.hintsEnabled ? .on : .off
        menuRefs["pinshadow"]?.state = Settings.pinShadow ? .on : .off
        for item in delayMenu.items where item.isEnabled && !item.isSeparatorItem {
            item.state = (item.tag == Settings.captureDelay) ? .on : .off
        }
        refreshRecentMenu()
    }

    // MARK: - 快捷键

    private func registerHotKeys() {
        guard hotKeysEnabled else { return }
        HotKeyCenter.shared.apply([
            .init(keyCode: KeyCode.f1, modifiers: Mods.none, name: "F1") { [weak self] in
                self?.takeShot()
            },
            .init(keyCode: KeyCode.f1, modifiers: Mods.cmd, name: "⌘F1") { [weak self] in
                self?.takeShotAndCopy()
            },
            .init(keyCode: KeyCode.f1, modifiers: Mods.shift, name: "⇧F1") { [weak self] in
                self?.quickSave()
            },
            .init(keyCode: KeyCode.f3, modifiers: Mods.none, name: "F3") { [weak self] in
                self?.pinClipboard()
            },
            .init(keyCode: KeyCode.f3, modifiers: Mods.shift, name: "⇧F3") { [weak self] in
                self?.togglePins()
            },
            .init(keyCode: KeyCode.f3, modifiers: Mods.cmd, name: "⌘F3") { [weak self] in
                self?.switchPinGroup()
            },
            // 备用：F 键被亮度/桌面占用时的替代组合
            .init(keyCode: KeyCode.s, modifiers: Mods.option | Mods.shift, name: "⌥⇧S") { [weak self] in
                self?.takeShot()
            },
            .init(keyCode: KeyCode.p, modifiers: Mods.option | Mods.shift, name: "⌥⇧P") { [weak self] in
                self?.pinClipboard()
            },
            .init(keyCode: KeyCode.t, modifiers: Mods.cmd | Mods.shift, name: "⇧⌘T") { [weak self] in
                self?.ocrCapture()
            },
            .init(keyCode: KeyCode.p, modifiers: Mods.cmd | Mods.shift, name: "⇧⌘P") { [weak self] in
                self?.perspectiveCapture()
            },
            .init(keyCode: KeyCode.r, modifiers: Mods.cmd | Mods.shift, name: "⇧⌘R") { [weak self] in
                self?.recordRegion()
            }
        ])
        if !HotKeyCenter.shared.failedNames.isEmpty,
           ProcessInfo.processInfo.environment["SNIPLITE_DEBUG"] != nil {
            FileHandle.standardError.write("热键注册失败：\(HotKeyCenter.shared.failedNames)\n".data(using: .utf8)!)
        }
    }

    @objc private func toggleHotKeys() {
        Log.write("动作：禁用快捷键 → \(!hotKeysEnabled ? "将禁用" : "将启用")")
        hotKeysEnabled.toggle()
        if hotKeysEnabled {
            registerHotKeys()
        } else {
            HotKeyCenter.shared.unregisterAll()
        }
        refreshMenu()
    }

    // MARK: - 动作

    @objc private func takeShot() {
        Log.write("动作：截屏（F1）")
        CaptureController.shared.start(mode: .normal)
    }

    @objc private func takeShotAndCopy() {
        Log.write("动作：截屏并自动复制（⌘F1）")
        CaptureController.shared.start(mode: .autoCopy)
    }

    @objc private func quickSave() {
        Log.write("动作：自定义截屏（⇧F1）")
        CaptureController.shared.quickSave()
    }

    @objc private func pinClipboard() {
        Log.write("动作：贴图（F3）")
        PinManager.pinFromPasteboard()
        refreshMenu()
    }

    @objc private func togglePins() {
        Log.write("动作：隐藏/显示贴图（⇧F3）")
        PinManager.toggleAll()
        refreshMenu()
    }

    @objc private func switchPinGroup() {
        Log.write("动作：切换贴图组（⌘F3）")
        PinManager.switchGroup()
        refreshMenu()
    }

    @objc private func toggleHints() {
        Settings.hintsEnabled.toggle()
        Log.write("动作：显示屏幕提示 → \(Settings.hintsEnabled)")
        refreshMenu()
        if Settings.hintsEnabled {
            Toast.show("已开启屏幕提示")
        }
    }

    @objc private func togglePinShadow() {
        let on = !Settings.pinShadow
        PinWindow.applyShadowToAll(on)
        Log.write("动作：贴图阴影 → \(on)（同时作用于 \(PinWindow.all.count) 张贴图）")
        refreshMenu()
        Toast.show(on ? "贴图阴影：开" : "贴图阴影：关", duration: 1.6)
    }

    @objc private func recordRegion() {
        Log.write("动作：录制区域")
        RecordingOverlay.beginRegion()
    }

    @objc private func openVideo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.canChooseDirectories = false
        panel.directoryURL = RecordingSession.saveDirectory()
        panel.message = "选一段录好的视频，进编辑器里看看、掐头去尾再导出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        VideoEditor.open(url)
    }

    @objc private func recordScreen() {
        Log.write("动作：录制屏幕")
        RecordingOverlay.beginScreen()
    }

    @objc private func ocrCapture() {
        Log.write("动作：捕获 OCR & QR")
        CaptureController.shared.start(mode: .ocr)
    }

    @objc private func perspectiveCapture() {
        Log.write("动作：四点透视校正")
        CaptureController.shared.start(mode: .perspective)
    }

    @objc private func captureLast() {
        Log.write("动作：捕获上次区域")
        CaptureController.shared.captureLastRegion()
    }

    @objc private func openAccessibility() {
        Log.write("动作：辅助功能权限")
        if ScrollSession.requestAccessibility() {
            Toast.show("辅助功能权限已开启，滚动捕获可自动滚屏")
        } else {
            ScrollSession.openAccessibilitySettings()
            Toast.show("在“隐私与安全性 → 辅助功能”里勾选 SnipSpot")
        }
    }

    @objc private func scrollCapture() {
        Log.write("动作：滚动捕获")
        // 延时交给"框完之后的倒计时"，这里不再重复等一遍
        CaptureController.shared.start(mode: .scroll, ignoringDelay: true)
    }

    @objc private func setDelay(_ sender: NSMenuItem) {
        Settings.captureDelay = sender.tag
        Log.write("动作：延时捕获 → \(sender.tag) 秒")
        refreshMenu()
        Toast.show(sender.tag == 0
                   ? "已关闭延时（滚动捕获默认等 3 秒）"
                   : "延时 \(sender.tag) 秒：截屏前会等这么久，滚动捕获也按这个时间等")
    }

    /// 点「最近捕获」＝把那张图按上次关闭时的位置和阴影重新贴回屏幕
    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        if !PinManager.pinRecent(url) {
            Toast.show("这张图读不出来了，改成用默认程序打开", duration: 2.4)
            NSWorkspace.shared.open(url)
        }
    }

    /// 「清空截屏历史（12 张 · 8.4 MB）」——把占用摆出来，用户才知道该不该清
    private func historyMenuTitle() -> String {
        let n = History.count()
        guard n > 0 else { return "清空截屏历史（暂无记录）" }
        return "清空截屏历史（\(n) 张 · \(History.sizeText())）"
    }

    /// 从托盘直接按「大小 大→小」打开面板：想清空间时少两步
    @objc private func openHistoryBySize() {
        openHistoryPanel()
        historyPanel?.apply(sort: 2)
        Log.write("动作：面板按大小排序")
    }

    @objc private func openHistoryPanel() {
        if historyPanel == nil {
            let p = HistoryPanelController()
            p.onChanged = { [weak self] in self?.refreshMenu() }
            p.onPin = { url in
                if !PinManager.pinRecent(url) {
                    Toast.show("这张图读不出来了，改成用默认程序打开", duration: 2.4)
                    NSWorkspace.shared.open(url)
                }
            }
            historyPanel = p
        }
        historyPanel?.armScrollRestore()
        historyPanel?.reload()
        historyPanel?.showWindow(nil)
        historyPanel?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openHistoryFolder() {
        NSWorkspace.shared.open(History.directory)
    }

    @objc private func openOriginalsFolder() {
        NSWorkspace.shared.open(History.originalsDirectory)
    }

    private func refreshRecentMenu() {
        recentMenu.removeAllItems()
        let files = Array(History.files().prefix(Settings.recentCount))
        if files.isEmpty {
            let empty = NSMenuItem(title: "（还没有捕获记录）", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recentMenu.addItem(empty)
        } else {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "zh_CN")
            fmt.dateFormat = "MM月dd日 HH:mm"
            for url in files {
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? Date()
                let info = CaptureThumbnail.load(url: url)
                let sizeText = info.map { "\($0.width) × \($0.height)" } ?? "图片"
                // 标注过的在标题前加个记号：缩略图是缩小的，改没改过一眼看不出来
                let marked = PinRecords.get(url.lastPathComponent)?.edited == true
                let text = "\(marked ? "✎ " : "")\(sizeText)   \(fmt.string(from: date))"
                let item = NSMenuItem(title: text, action: #selector(openRecent(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = url
                // 菜单自带的 image 会被压成 16pt，缩略图看不清，这里用自绘的行视图
                let row = RecentRowView(title: text, thumb: info?.image, ratio: info?.aspect)
                row.onClick = { [weak self, weak item] in
                    guard let self, let item else { return }
                    self.openRecent(item)
                }
                // 标注过的、且备份还在：右键可以贴回没标注的原图
                let backup = History.originalsDirectory.appendingPathComponent(url.lastPathComponent)
                if marked, FileManager.default.fileExists(atPath: backup.path) {
                    row.onRightClick = { [weak self, weak row] point in
                        guard let self, let row else { return }
                        self.showRecentContextMenu(for: url, at: point, in: row)
                    }
                }
                item.view = row
                recentMenu.addItem(item)
            }
            recentMenu.addItem(.separator())
            let anyMarked = files.contains { PinRecords.get($0.lastPathComponent)?.edited == true }
            let hint = NSMenuItem(title: anyMarked ? "点条目 = 按原位重新贴回 · ✎ 条目可右键贴回原图"
                                                  : "点条目 = 按原位重新贴回",
                                  action: nil, keyEquivalent: "")
            hint.isEnabled = false
            recentMenu.addItem(hint)
            let folder = NSMenuItem(title: "打开历史文件夹", action: #selector(openHistoryFolder),
                                    keyEquivalent: "")
            folder.target = self
            recentMenu.addItem(folder)
            let panel = NSMenuItem(title: "在历史面板里查看全部…", action: #selector(openHistoryPanel),
                                   keyEquivalent: "")
            panel.target = self
            recentMenu.addItem(panel)
            let originals = NSMenuItem(title: anyMarked ? "打开原图备份文件夹"
                                                        : "打开原图备份文件夹（暂无）",
                                       action: anyMarked ? #selector(openOriginalsFolder) : nil,
                                       keyEquivalent: "")
            if anyMarked { originals.target = self } else { originals.isEnabled = false }
            recentMenu.addItem(originals)
        }
    }

    /// 「最近捕获」行上的右键菜单：目前只有「贴回原图（未标注）」和「在 Finder 中显示」
    private func showRecentContextMenu(for url: URL, at point: NSPoint, in view: NSView) {
        let menu = NSMenu()
        let pinOriginal = NSMenuItem(title: "贴回原图（未标注）",
                                     action: #selector(pinOriginalBackup(_:)), keyEquivalent: "")
        pinOriginal.target = self
        pinOriginal.representedObject = url
        menu.addItem(pinOriginal)
        let overwrite = NSMenuItem(title: "用原图替换这条历史（去掉标注）",
                                   action: #selector(replaceWithOriginal(_:)), keyEquivalent: "")
        overwrite.target = self
        overwrite.representedObject = url
        menu.addItem(overwrite)
        let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealRecent(_:)),
                                keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = url
        menu.addItem(reveal)
        menu.popUp(positioning: nil, at: point, in: view)
    }

    @objc private func revealRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// 把标注前的原图贴回屏幕：落成一条新历史，原来那条（标注版）不动
    @objc private func pinOriginalBackup(_ sender: NSMenuItem) {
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
        Log.write("动作：贴回原图 \(url.lastPathComponent)（新历史 \(newURL?.lastPathComponent ?? "无")）")
    }

    /// 用原图覆盖这条历史：这条变成没标注的样子，✎ 消失，文件名不变
    @objc private func replaceWithOriginal(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let key = url.lastPathComponent
        guard History.promoteOriginal(at: key) else {
            Toast.show("原图覆盖失败：备份可能已不在")
            Log.write("动作：用原图替换历史失败 \(key)")
            return
        }
        // 屏幕上如果有这张图的贴图，也换成原图，不然看到的还是旧标注
        for pin in PinWindow.all where pin.historyKey == key {
            if let img = NSImage(contentsOf: url) {
                pin.setImage(img, remember: false, reason: "用原图替换")
                // 这张图现在算是干净的了，别再标成「标注过」
                pin.hasEdits = false
                pin.saveState()
            }
        }
        refreshRecentMenu()
        Toast.show("已用原图替换，标注没了")
        Log.write("动作：用原图替换历史 \(key)")
    }

    @objc private func configureRecentCount() {
        let alert = NSAlert()
        alert.messageText = "最近捕获显示多少条"
        alert.informativeText = "默认 10 条，最多 100 条。菜单太长反而不方便，建议 10~20 条就够用。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        field.stringValue = "\(Settings.recentCount)"
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let v = Int(field.stringValue.trimmingCharacters(in: .whitespaces)) ?? Settings.recentCount
        Settings.recentCount = v
        Log.write("动作：最近捕获数量 → \(Settings.recentCount)")
        refreshMenu()
        Toast.show("最近捕获显示 \(Settings.recentCount) 条")
    }

    @objc private func clearHistory() {
        Log.write("动作：清空截屏历史")
        let n = History.clear()
        refreshMenu()
        let a = NSAlert()
        a.messageText = n > 0 ? "已清空 \(n) 张截屏历史" : "截屏历史是空的"
        a.informativeText = n > 0
            ? "文件都在 ~/Library/Application Support/SnipSpot/history，已全部删除。"
            : "每次出图都会在这里留一份 PNG，最多 50 张。"
        a.runModal()
    }

    /// 手动跑一次清理（先给预览，确认才删）
    @objc private func pruneNow() {
        let plan = History.prunePlan()
        guard !plan.urls.isEmpty else {
            let a = NSAlert()
            a.messageText = "现在没有需要清理的"
            a.informativeText = AutoPrune.summary + "\n规则可以在「截屏历史」面板底栏的「清理规则…」里改。"
            a.addButton(withTitle: "好")
            a.runModal()
            return
        }
        let mb = Double(plan.bytes) / 1024 / 1024
        let a = NSAlert()
        a.messageText = "这一轮会删 \(plan.urls.count) 张"
        a.informativeText = String(format: "共 %.1f MB。带标签的已按规则跳过。删掉不可恢复，要执行吗？", mb)
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "算了")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let n = AutoPrune.run()
        refreshMenu()
        let done = NSAlert()
        done.messageText = "删了 \(n) 张 · " + String(format: "%.1f MB", mb)
        done.addButton(withTitle: "好")
        done.runModal()
    }

    /// 把系统开关"将 F1、F2 等键用作标准功能键"打开，之后 F1/F3 不再发亮度、调度中心，
    /// 直接作为普通功能键，快捷键就能直接按（不用再按 Fn）。
    @objc private func setStandardFunctionKeys() {
        let a = NSAlert()
        a.messageText = "把 F1/F3 变成标准功能键？"
        a.informativeText = """
        开启后按 F1、F2、F3 不再调亮度、开调度中心，而是直接当功能键用，SnipSpot 的快捷键就能一按就响。

        代价是：调亮度要按 Fn+F1 / Fn+F2，看调度中心要按 Fn+F3（触控板四指上滑仍可用）。
        随时可以在"系统设置 → 键盘"里改回来。
        """
        a.addButton(withTitle: "开启")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        p.arguments = ["write", "NSGlobalDomain", "com.apple.keyboard.fnState", "-bool", "true"]
        try? p.run()
        p.waitUntilExit()
        Log.write("已开启标准功能键（com.apple.keyboard.fnState=true）")
        NSSound(named: "Glass")?.play()
    }

    @objc private func showDiagnostics() {
        let hk = HotKeyCenter.shared
        let a = NSAlert()
        a.messageText = "快捷键诊断"
        a.informativeText = """
        快捷键通道：\(hk.mode)
        已注册：\(hk.registeredNames.joined(separator: "、"))\(hk.registeredNames.isEmpty ? "（无）" : "")
        注册失败：\(hk.failedNames.isEmpty ? "无" : hk.failedNames.joined(separator: "、"))
        辅助功能权限：\(HotKeyCenter.accessibilityTrusted ? "已授权" : "未授权")
        屏幕录制权限：\(ScreenCapturer.hasPermission() ? "已授权" : "未授权")
        截屏历史：\(History.count()) 张

        F1/F3 默认是亮度、调度中心键：要么按 Fn+F1，要么在"键盘"设置里把 F1、F2 设为标准功能键。
        日志文件：~/Library/Application Support/SnipSpot/events.log
        """
        a.addButton(withTitle: "打开辅助功能设置")
        a.addButton(withTitle: "打开键盘设置")
        a.addButton(withTitle: "好")
        let r = a.runModal()
        if r == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        } else if r == .alertSecondButtonReturn,
                  let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func showSelfCheck() {
        DiagnosticsWindowController.show()
    }

    @objc private func checkPermission() {
        if ScreenCapturer.hasPermission() {
            let a = NSAlert()
            a.messageText = "屏幕录制权限正常"
            a.informativeText = "可以直接用 F1 截图了。"
            a.runModal()
        } else {
            ScreenCapturer.requestPermission()
            let a = NSAlert()
            a.messageText = "还没有屏幕录制权限"
            a.informativeText = "请在“系统设置 → 隐私与安全性 → 屏幕录制”中勾选 SnipSpot，然后重启程序。"
            a.addButton(withTitle: "打开系统设置")
            a.addButton(withTitle: "好")
            if a.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func dumpMenu() {
        guard let menu = statusItem.menu else { return }
        for item in menu.items {
            if item.isSeparatorItem { print("----"); continue }
            var mods = ""
            let m = item.keyEquivalentModifierMask
            if m.contains(.control) { mods += "⌃" }
            if m.contains(.option) { mods += "⌥" }
            if m.contains(.shift) { mods += "⇧" }
            if m.contains(.command) { mods += "⌘" }
            let key: String
            if item.keyEquivalent.isEmpty {
                key = ""
            } else if let sc = item.keyEquivalent.unicodeScalars.first, sc.value >= 0xF704 {
                key = "Fn(\(sc.value))"
            } else {
                key = item.keyEquivalent.uppercased()
            }
            let state = item.state == .on ? " [✓]" : ""
            print("\(item.title)\(state)   →  \(mods)\(key)")
            if let sub = item.submenu {
                refreshMenu()
                for s in sub.items {
                    let st = s.state == .on ? " [✓]" : ""
                    print("    └ \(s.title)\(st)")
                }
            }
        }
        print("\n热键注册：\(HotKeyCenter.shared.registeredNames)  失败：\(HotKeyCenter.shared.failedNames)")
        print("截屏历史：\(History.count()) 张")
    }

    private func testFlow() {
        func img(_ color: NSColor) -> NSImage {
            let i = NSImage(size: NSSize(width: 40, height: 30))
            i.lockFocus()
            color.setFill()
            NSRect(x: 0, y: 0, width: 40, height: 30).fill()
            i.unlockFocus()
            return i
        }
        let before = History.count()
        History.add(img(.systemRed))
        History.add(img(.systemBlue))
        print("历史：\(before) → \(History.count())")

        let screen = NSScreen.main!
        PinManager.pin(image: img(.systemGreen), at: NSPoint(x: 200, y: 200), screen: screen)
        PinManager.pin(image: img(.systemYellow), at: NSPoint(x: 300, y: 300), screen: screen)
        print("贴图窗口数：\(PinWindow.all.count)，第1组：\(PinManager.pinCount(inGroup: 0))")

        print("↧ 隐藏：", PinManager.toggleAll(), "→ 隐藏态 \(PinManager.pinsHidden)，可见 \(PinWindow.all.filter { $0.isVisible }.count)")
        print("↥ 显示：", PinManager.toggleAll(), "→ 隐藏态 \(PinManager.pinsHidden)，可见 \(PinWindow.all.filter { $0.isVisible }.count)")

        let g = PinManager.switchGroup()
        print("切组后当前组：第 \(g + 1) 组，本组贴图 \(PinManager.pinCount(inGroup: g))，可见 \(PinWindow.all.filter { $0.isVisible }.count)")
        _ = PinManager.switchGroup()
        print("再切一组回到第 \(PinManager.currentGroup + 1) 组")

        let n = History.clear()
        print("清空历史：删除 \(n) 张，剩余 \(History.count())")
        print("屏幕录制权限：\(ScreenCapturer.hasPermission())")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
    }

    @objc private func openSettings() {
        SettingsWindowController.show()
    }

    @objc private func checkForUpdates() { AppUpdater.shared.checkManual() }

    @objc private func showUpdateSettings() { AppUpdater.shared.showSettings() }

    @objc private func showAbout() {
        let a = NSAlert()
        a.messageText = "snipspot 1.1"
        a.informativeText = """
        参考开源项目 MrTangLuyao/sniplite 的交互，用 Swift + ScreenCaptureKit 原生实现的 macOS 版本。

        截屏 F1 · 截屏并自动复制 ⌘F1 · 自定义截屏 ⇧F1
        贴图 F3 · 隐藏/显示所有贴图 ⇧F3 · 切换贴图组 ⌘F3

        F1 默认是亮度键：按 Fn+F1，或在“系统设置 → 键盘”里把 F1、F2 设为标准功能键。
        截图界面：拖动框选，双击全屏，回车复制，⌘S 保存，⌘T 贴图，Esc 退出。
        """
        a.runModal()
    }
}

// 只允许一个实例在跑，避免出现两个托盘图标、快捷键互相抢
if let bid = Bundle.main.bundleIdentifier {
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
        .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if !others.isEmpty {
        FileHandle.standardError.write("已有实例在运行：\(others.map { $0.processIdentifier })，退出\n".data(using: .utf8)!)
        exit(0)
    } else {
        FileHandle.standardError.write("单实例检查：没有其它实例\n".data(using: .utf8)!)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

/// 最近捕获用的缩略图：直接读 PNG 文件头拿像素尺寸，再抽一张小图给菜单
enum CaptureThumbnail {

    struct Info {
        let image: NSImage
        let width: Int
        let height: Int
        let aspect: CGFloat
    }

    static func load(url: URL, maxSide: CGFloat = 44) -> Info? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let pxW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let pxH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 160
        ]
        guard var cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        // 长截图整张压进 44pt 里就只剩一片白，取顶部一段（约 3:2）当预览更有信息量
        let topH = Int(Double(cg.width) / 1.5)
        if cg.height > topH, topH > 0,
           let cropped = cg.cropping(to: CGRect(x: 0, y: 0, width: cg.width, height: topH)) {
            cg = cropped
        }
        let aspect = CGFloat(cg.width) / CGFloat(max(1, cg.height))
        var w = maxSide
        var h = w / aspect
        if h > maxSide { h = maxSide; w = h * aspect }
        // 统一塞进一个方框里（四周留白），菜单宽度才不会被撑开
        let canvas = NSImage(size: NSSize(width: maxSide, height: maxSide))
        canvas.lockFocus()
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: maxSide, height: maxSide).fill()
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        img.draw(in: NSRect(x: (maxSide - w) / 2, y: (maxSide - h) / 2, width: w, height: h))
        canvas.unlockFocus()
        return Info(image: canvas, width: pxW, height: pxH, aspect: aspect)
    }
}

/// 「最近捕获」里的一行：左边缩略图，右边尺寸 + 时间（菜单自带 image 会被压成 16pt，只能自绘）
final class RecentRowView: NSView {

    private let title: String
    private let thumb: NSImage?
    private let ratio: CGFloat?
    private var hovered = false
    private var tracking: NSTrackingArea?
    var onClick: (() -> Void)?
    /// 右键（或 Control + 左键）：弹出「贴回原图」这类附加动作
    var onRightClick: ((NSPoint) -> Void)?

    init(title: String, thumb: NSImage?, ratio: CGFloat?) {
        self.title = title
        self.thumb = thumb
        self.ratio = ratio
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 46))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 320, height: 46) }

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
        guard let act = onRightClick else { return }
        act(event.locationInWindow)
    }

    override func mouseDown(with event: NSEvent) {
        // Control + 左键 = 右键，给没有右键习惯的时候也留个口子
        if event.modifierFlags.contains(.control), let act = onRightClick {
            act(event.locationInWindow)
            return
        }
        // 自绘菜单项不会自动触发 action，这里手动关掉菜单再执行
        let act = onClick
        DispatchQueue.main.async { act?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered {
            NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5).fill()
        }
        let box = NSRect(x: 12, y: 5, width: 64, height: 36)
        if let thumb {
            NSColor.white.setFill()
            NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
            NSColor.black.withAlphaComponent(0.14).setStroke()
            let border = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
            border.lineWidth = 1
            border.stroke()

            var w = box.width - 4
            var h = w / max(0.2, ratio ?? 1)
            if h > box.height - 4 {
                h = box.height - 4
                w = h * max(0.2, ratio ?? 1)
            }
            let r = NSRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
            thumb.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: hovered ? NSColor.white : NSColor.labelColor
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: NSPoint(x: box.maxX + 12, y: (bounds.height - size.height) / 2),
                                 withAttributes: attrs)
    }
}

extension AppDelegate {

    /// 在 AX 菜单树里找某个菜单项的位置（屏幕坐标，左上原点）
    static func findMenuItemPosition(title: String) -> CGPoint? {
        let app = AXUIElementCreateApplication(getpid())
        func search(_ e: AXUIElement, _ depth: Int) -> CGPoint? {
            guard depth < 12 else { return nil }
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &roleRef)
            let role = (roleRef as? String) ?? ""
            if role == "AXMenuItem" {
                var tRef: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &tRef)
                if let t = tRef as? String, t.contains(title) {
                    var pRef: CFTypeRef?, sRef: CFTypeRef?
                    AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pRef)
                    AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &sRef)
                    var p = CGPoint.zero, sz = CGSize.zero
                    if let pRef { AXValueGetValue(pRef as! AXValue, .cgPoint, &p) }
                    if let sRef { AXValueGetValue(sRef as! AXValue, .cgSize, &sz) }
                    return CGPoint(x: p.x + sz.width / 2, y: p.y + sz.height / 2)
                }
            }
            var kidsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kidsRef) == .success,
               let kids = kidsRef as? [AXUIElement] {
                for k in kids { if let hit = search(k, depth + 1) { return hit } }
            }
            return nil
        }
        return search(app, 0)
    }
}

extension Collection where Index == Int {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
