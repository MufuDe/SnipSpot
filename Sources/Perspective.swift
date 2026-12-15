import AppKit
import CoreImage

/// 四点透视校正：把屏幕上随手框出来的任意四边形（梯形、斜拍、透视变形都行）
/// 拉直成正的矩形。走 Core Image 的 CIPerspectiveCorrection，是真正的
/// 单应性（homography）变换，不是简单拉伸。
enum Perspective {

    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    /// 顶点顺序固定：左上、右上、右下、左下
    enum Corner: Int, CaseIterable {
        case topLeft, topRight, bottomRight, bottomLeft
        var label: String {
            switch self {
            case .topLeft: return "左上"
            case .topRight: return "右上"
            case .bottomRight: return "右下"
            case .bottomLeft: return "左下"
            }
        }
    }

    /// 校正。`quad` 是原图里的像素坐标，左上为原点、y 向下（跟视图坐标一致）。
    /// - Parameters:
    ///   - cg: 原图（整屏截图）
    ///   - quad: 4 个顶点，顺序 左上、右上、右下、左下
    ///   - outSize: 目标输出像素尺寸
    static func warp(cg: CGImage, quad: [CGPoint], outSize: CGSize) -> CGImage? {
        guard quad.count == 4 else { return nil }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        // Core Image 是左下原点，y 要翻过来
        let pts = quad.map { CGPoint(x: $0.x, y: h - $0.y) }
        guard pts.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        // 退化四边形（面积≈0）直接放弃，避免 CI 出黑图
        guard abs(area(pts)) > 1 else { return nil }
        _ = w

        let ci = CIImage(cgImage: cg)
        guard let f = CIFilter(name: "CIPerspectiveCorrection",
                               parameters: [
                                "inputImage": ci,
                                "inputTopLeft": CIVector(cgPoint: pts[0]),
                                "inputTopRight": CIVector(cgPoint: pts[1]),
                                "inputBottomRight": CIVector(cgPoint: pts[2]),
                                "inputBottomLeft": CIVector(cgPoint: pts[3])
                               ]),
              var out = f.outputImage
        else { return nil }

        // CIPerspectiveCorrection 出来的矩形尺寸是按四个点的外接范围算的，
        // 尺寸和比例都不可控，这里统一缩放到用户要的分辨率。
        let ext = out.extent
        guard ext.width > 0.5, ext.height > 0.5 else { return nil }
        let sx = outSize.width / ext.width
        let sy = outSize.height / ext.height
        out = out.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        let rect = CGRect(x: out.extent.minX, y: out.extent.minY,
                          width: outSize.width, height: outSize.height).integral
        guard let result = context.createCGImage(out, from: rect) else { return nil }
        return result
    }

    /// 默认输出尺寸（像素）：上下两条边的均值当宽、左右两条边当高，
    /// 这样拉出来的比例跟原文档接近，不会明显被压扁或拉长。
    static func naturalSize(quad: [CGPoint], scale: CGFloat) -> CGSize {
        guard quad.count == 4 else { return CGSize(width: 100, height: 100) }
        let top = dist(quad[0], quad[1])
        let bottom = dist(quad[3], quad[2])
        let left = dist(quad[0], quad[3])
        let right = dist(quad[1], quad[2])
        let w = max(16, ((top + bottom) / 2) * scale)
        let h = max(16, ((left + right) / 2) * scale)
        return CGSize(width: w.rounded(), height: h.rounded())
    }

    static func dist(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(b.x - a.x, b.y - a.y) }

    /// 鞋带公式算面积（用来看四边形是不是退化了）
    static func area(_ q: [CGPoint]) -> CGFloat {
        guard q.count == 4 else { return 0 }
        var s: CGFloat = 0
        for i in 0..<4 {
            let a = q[i], b = q[(i + 1) % 4]
            s += a.x * b.y - b.x * a.y
        }
        return s / 2
    }
}