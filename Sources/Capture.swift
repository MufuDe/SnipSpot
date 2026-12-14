import AppKit
import ScreenCaptureKit
import CoreImage

struct ScreenShot {
    let screen: NSScreen
    let cg: CGImage
    let image: NSImage          // 用于预览，size = 屏幕 point 尺寸
    let pixelated: NSImage      // 马赛克源图
    let sampler: PixelSampler?
    let scale: CGFloat          // 像素 / point
}

/// 直接从 CGImage 里取像素颜色，用于放大镜下的取色。
final class PixelSampler {
    private let bytes: [UInt8]
    let width: Int
    let height: Int

    init?(cg: CGImage) {
        let w = cg.width
        let h = cg.height
        width = w
        height = h
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress,
                                      width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        if !ok { return nil }
        bytes = buffer
    }

    struct Flood {
        let x0: Int, y0: Int, x1: Int, y1: Int
        let count: Int
        var width: Int { x1 - x0 + 1 }
        var height: Int { y1 - y0 + 1 }
        var fill: CGFloat { CGFloat(count) / CGFloat(max(1, width * height)) }
    }

    /// 从种子像素做“颜色相近”的连通区域填充（扫描线法），返回它的外接矩形。
    /// clip 用像素坐标（左上原点），限定只在某个窗口里找，避免串到别的窗口。
    func floodBounds(from seedX: Int, _ seedY: Int,
                     clip: (x0: Int, y0: Int, x1: Int, y1: Int),
                     tolerance: Int = 14, maxPixels: Int = 2_000_000) -> Flood? {
        let cx0 = max(0, clip.x0), cy0 = max(0, clip.y0)
        let cx1 = min(width - 1, clip.x1), cy1 = min(height - 1, clip.y1)
        guard seedX >= cx0, seedX <= cx1, seedY >= cy0, seedY <= cy1 else { return nil }
        let si = (seedY * width + seedX) * 4
        let sr = Int(bytes[si]), sg = Int(bytes[si + 1]), sb = Int(bytes[si + 2])

        var visited = [Bool](repeating: false, count: width * height)
        func match(_ x: Int, _ y: Int) -> Bool {
            let i = (y * width + x) * 4
            return abs(Int(bytes[i]) - sr) <= tolerance
                && abs(Int(bytes[i + 1]) - sg) <= tolerance
                && abs(Int(bytes[i + 2]) - sb) <= tolerance
        }

        var minX = seedX, maxX = seedX, minY = seedY, maxY = seedY, count = 0
        var stack: [(Int, Int)] = [(seedX, seedY)]
        while let seed = stack.popLast() {
            let sy = seed.1
            var l = seed.0
            if visited[sy * width + l] || !match(l, sy) { continue }
            while l > cx0, !visited[sy * width + l - 1], match(l - 1, sy) { l -= 1 }
            var r = seed.0
            while r < cx1, !visited[sy * width + r + 1], match(r + 1, sy) { r += 1 }
            for x in l...r { visited[sy * width + x] = true }
            count += r - l + 1
            if count > maxPixels { return nil }
            minX = min(minX, l); maxX = max(maxX, r)
            minY = min(minY, sy); maxY = max(maxY, sy)
            // 上下两行：把与 [l, r] 有交叠的连续区段各压一个种子
            for ny in [sy - 1, sy + 1] where ny >= cy0 && ny <= cy1 {
                var x = l
                while x <= r {
                    if !visited[ny * width + x], match(x, ny) {
                        var nx = x
                        while nx <= r, !visited[ny * width + nx], match(nx, ny) { nx += 1 }
                        stack.append((x, ny))
                        x = nx + 1
                    } else {
                        x += 1
                    }
                }
            }
        }
        guard count > 0 else { return nil }
        return Flood(x0: minX, y0: minY, x1: maxX, y1: maxY, count: count)
    }

    /// 窗口里出现最多的颜色（当成“底色”）
    func dominantColor(clip: (x0: Int, y0: Int, x1: Int, y1: Int)) -> (Int, Int, Int)? {
        let cx0 = max(0, clip.x0), cy0 = max(0, clip.y0)
        let cx1 = min(width - 1, clip.x1), cy1 = min(height - 1, clip.y1)
        guard cx1 > cx0, cy1 > cy0 else { return nil }
        var hist: [Int: Int] = [:]
        var y = cy0
        while y <= cy1 {
            var x = cx0
            while x <= cx1 {
                let i = (y * width + x) * 4
                let key = (Int(bytes[i]) >> 3) << 10 | (Int(bytes[i + 1]) >> 3) << 5 | (Int(bytes[i + 2]) >> 3)
                hist[key, default: 0] += 1
                x += 4
            }
            y += 4
        }
        guard let (key, _) = hist.max(by: { $0.value < $1.value }) else { return nil }
        return (((key >> 10) & 31) << 3, ((key >> 5) & 31) << 3, (key & 31) << 3)
    }

    /// 文字/内容行兜底：以窗口底色为背景，找光标所在那一“带”有内容像素的行范围，
    /// 再横向收到内容边缘，得到一句/一段的包围盒。适合微信这种自绘界面。
    func inkBounds(seedX: Int, _ seedY: Int,
                   clip: (x0: Int, y0: Int, x1: Int, y1: Int),
                   tolerance: Int = 26, maxBandHeight: Int = 800) -> Flood? {
        let cx0 = max(0, clip.x0), cy0 = max(0, clip.y0)
        let cx1 = min(width - 1, clip.x1), cy1 = min(height - 1, clip.y1)
        guard seedX >= cx0, seedX <= cx1, seedY >= cy0, seedY <= cy1 else { return nil }
        guard let bg = dominantColor(clip: (cx0, cy0, cx1, cy1)) else { return nil }
        let (br, bgc, bb) = bg

        func isInk(_ x: Int, _ y: Int) -> Bool {
            let i = (y * width + x) * 4
            return abs(Int(bytes[i]) - br) > tolerance
                || abs(Int(bytes[i + 1]) - bgc) > tolerance
                || abs(Int(bytes[i + 2]) - bb) > tolerance
        }
        // 只看光标左右各 220px 这一条竖带，别把整行别的列算进来
        let sx0 = max(cx0, seedX - 220), sx1 = min(cx1, seedX + 220)
        func rowHasInk(_ y: Int) -> Bool {
            var x = sx0
            var hits = 0
            while x <= sx1 {
                if isInk(x, y) { hits += 1; if hits >= 2 { return true } }
                x += 1
            }
            return false
        }

        let dbg = ProcessInfo.processInfo.environment["SNIPSPOT_HOVERLOG"] != nil
        if dbg {
            let msg = "INK seed=\(seedX),\(seedY) bg=\(bg) rowInk=\(rowHasInk(seedY)) clip=\(clip)\n"
            FileHandle.standardError.write(msg.data(using: .utf8)!)
        }
        // 光标可能正好压在行间空隙上：上下就近找一行有内容的
        var seedRow = seedY
        if !rowHasInk(seedRow) {
            var d = 1
            var found = false
            while d <= 26 {
                if seedY - d >= cy0, rowHasInk(seedY - d) { seedRow = seedY - d; found = true; break }
                if seedY + d <= cy1, rowHasInk(seedY + d) { seedRow = seedY + d; found = true; break }
                d += 1
            }
            if !found { return nil }
        }
        var top = seedRow
        while top - 1 >= cy0, rowHasInk(top - 1), seedRow - top < maxBandHeight { top -= 1 }
        var bottom = seedRow
        while bottom + 1 <= cy1, rowHasInk(bottom + 1), bottom - seedRow < maxBandHeight { bottom += 1 }

        func colHasInk(_ x: Int) -> Bool {
            var y = top
            while y <= bottom {
                if isInk(x, y) { return true }
                y += 1
            }
            return false
        }
        // 先在整行宽度上标出哪些列有内容，再从光标所在的列往两边扩（允许 40px 的空隙算同一句）
        var inkCol = [Bool](repeating: false, count: cx1 - cx0 + 1)
        for x in cx0...cx1 { inkCol[x - cx0] = colHasInk(x) }
        var sx = seedX
        if !inkCol[sx - cx0] {
            // 光标正好落在字缝里：就近吸附到有内容的列
            var d = 1
            while d < 60, sx - d >= cx0 || sx + d <= cx1 {
                if sx - d >= cx0, inkCol[sx - d - cx0] { sx -= d; break }
                if sx + d <= cx1, inkCol[sx + d - cx0] { sx += d; break }
                d += 1
            }
        }
        var left = sx
        var gap = 0
        while left - 1 >= cx0 {
            if inkCol[left - 1 - cx0] { left -= 1; gap = 0 }
            else if gap < 40 { left -= 1; gap += 1 }
            else { left += gap; break }
        }
        var right = sx
        gap = 0
        while right + 1 <= cx1 {
            if inkCol[right + 1 - cx0] { right += 1; gap = 0 }
            else if gap < 40 { right += 1; gap += 1 }
            else { right -= gap; break }
        }
        // 单行文字本来就薄，太薄的带子往外撑一点，保证框看着是个框
        let minH = 30
        if bottom - top + 1 < minH {
            let need = (minH - (bottom - top + 1)) / 2 + 1
            top = max(cy0, top - need)
            bottom = min(cy1, bottom + need)
        }
        if dbg {
            FileHandle.standardError.write("INK2 top=\(top) bottom=\(bottom) left=\(left) right=\(right) sx=\(sx)\n".data(using: .utf8)!)
        }
        guard right > left, bottom > top else { return nil }
        let count = (right - left + 1) * (bottom - top + 1)
        return Flood(x0: left, y0: top, x1: right, y1: bottom, count: count)
    }

    func color(atPixel px: Int, _ py: Int) -> NSColor? {
        guard px >= 0, py >= 0, px < width, py < height else { return nil }
        let i = (py * width + px) * 4
        guard i + 2 < bytes.count else { return nil }
        return NSColor(srgbRed: CGFloat(bytes[i]) / 255,
                       green: CGFloat(bytes[i + 1]) / 255,
                       blue: CGFloat(bytes[i + 2]) / 255,
                       alpha: 1)
    }
}

enum ScreenCapturer {

    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestPermission() {
        CGRequestScreenCaptureAccess()
    }

    static func captureAll() async throws -> [ScreenShot] {
        let content = try await SCShareableContent.excludingDesktopWindows(false,
                                                                          onScreenWindowsOnly: true)
        var result: [ScreenShot] = []
        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let displayID = CGDirectDisplayID(num.uint32Value)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else { continue }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.showsCursor = false
            // 关键：不指定宽高时系统会按 1920x1080 输出，Retina 屏上会被拉大 → 截图发虚。
            // 这里按物理像素（点尺寸 × backingScaleFactor）取满分辨率。
            let pxScale = screen.backingScaleFactor > 0 ? screen.backingScaleFactor : 2
            cfg.width = max(1, Int((screen.frame.width * pxScale).rounded()))
            cfg.height = max(1, Int((screen.frame.height * pxScale).rounded()))
            cfg.scalesToFit = false
            cfg.captureResolution = .best

            guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                       configuration: cfg) else { continue }
            // 用实际像素宽 / 屏幕点宽 反推缩放，坐标映射才不会错
            let scale = CGFloat(cg.width) / max(1, screen.frame.width)
            let image = NSImage(cgImage: cg, size: screen.frame.size)
            result.append(ScreenShot(screen: screen,
                                     cg: cg,
                                     image: image,
                                     pixelated: pixelated(cg: cg, scale: scale) ?? image,
                                     sampler: PixelSampler(cg: cg),
                                     scale: scale))
        }
        return result
    }

    /// 万一 ScreenCaptureKit 拿不到画面（老系统 / 特殊显示器），退回到 CGDisplay 抓屏
    static func captureFallback() -> [ScreenShot] {
        var result: [ScreenShot] = []
        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let displayID = CGDirectDisplayID(num.uint32Value)
            guard let cg = CGDisplayCreateImage(displayID) else { continue }
            let scale = CGFloat(cg.width) / max(1, screen.frame.width)
            result.append(ScreenShot(screen: screen, cg: cg,
                                     image: NSImage(cgImage: cg, size: screen.frame.size),
                                     pixelated: pixelated(cg: cg, scale: scale) ?? NSImage(cgImage: cg, size: screen.frame.size),
                                     sampler: PixelSampler(cg: cg),
                                     scale: scale))
        }
        return result
    }

    static func pixelated(cg: CGImage, scale: CGFloat) -> NSImage? {
        let ci = CIImage(cgImage: cg)
        guard let f = CIFilter(name: "CIPixellate") else { return nil }
        f.setValue(ci, forKey: kCIInputImageKey)
        f.setValue(14 * scale, forKey: kCIInputScaleKey)
        guard let out = f.outputImage,
              let cgOut = CIContext(options: nil).createCGImage(out, from: ci.extent) else { return nil }
        return NSImage(cgImage: cgOut,
                       size: NSSize(width: CGFloat(cgOut.width) / scale,
                                    height: CGFloat(cgOut.height) / scale))
    }
}