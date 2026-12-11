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
            // 不指定宽高：让系统按显示器原生像素输出，避免 Retina 下被二次缩放
            let cfg = SCStreamConfiguration()
            cfg.showsCursor = false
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

    private static func pixelated(cg: CGImage, scale: CGFloat) -> NSImage? {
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