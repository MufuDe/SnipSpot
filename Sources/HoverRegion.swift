import AppKit
import ApplicationServices

/// 光标悬停时自动识别“能包住光标的最小规则矩形”（窗口、面板、列表项、按钮、图片都算）。
/// 只读，不改动别的 App；需要辅助功能权限。
enum HoverRegion {

    /// 参数 point：屏幕全局坐标，左上原点（和 AX 一致）
    /// 返回：识别到的矩形（同样是左上原点）
    static func detect(at point: CGPoint, limitTo screen: NSScreen) -> CGRect? {
        guard let el = elementAt(point) else { return nil }
        let minW: CGFloat = 40
        let minH: CGFloat = 32
        let screenMax = screen.frame.width * screen.frame.height * 0.92
        var best: CGRect?
        var cur: AXUIElement? = el
        var depth = 0
        while let node = cur, depth < 16 {
            depth += 1
            if let r = frame(of: node), r.width >= minW, r.height >= minH,
               r.width * r.height <= screenMax, r.contains(point) {
                // 越往上越大，取第一个（也就是最小的那个）合适的即可
                if best == nil { best = r }
            }
            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleRef)
            if (roleRef as? String) == "AXWindow", best != nil { break }
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parentRef) == .success,
               let p = parentRef {
                cur = p as! AXUIElement
            } else { break }
        }
        return best
    }

    /// 调试用：把命中窗口的 AX 子树前几层打出来（role / 位置 / 尺寸 / 子节点数）
    static func debugTree(at point: CGPoint, maxDepth: Int) -> [String]? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        var out: [String] = []
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pidN = info[kCGWindowOwnerPID as String] as? Int32, pidN != getpid() else { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"] else { continue }
            guard point.x >= x, point.x <= x + w, point.y >= y, point.y <= y + h else { continue }
            let app = AXUIElementCreateApplication(pidN)
            AXUIElementSetMessagingTimeout(app, 1.0)
            var winsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef) == .success,
                  let wins = winsRef as? [AXUIElement], let win = wins.first else { continue }
            walk(win, depth: 0, maxDepth: maxDepth, point: point, into: &out)
            return out
        }
        return out
    }

    private static func walk(_ el: AXUIElement, depth: Int, maxDepth: Int, point: CGPoint, into out: inout [String]) {
        if out.count > 120 { return }
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
        let role = (roleRef as? String) ?? "?"
        let f = frame(of: el)
        var kidsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef)
        let kids = (kidsRef as? [AXUIElement]) ?? []
        let pad = String(repeating: "  ", count: depth)
        let contains = f.map { $0.contains(point) } ?? false
        out.append("\(pad)\(role) frame=\(f.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "nil") 含点=\(contains) kidsErr=\(err.rawValue) kids=\(kids.count)")
        guard depth < maxDepth else { return }
        for k in kids.prefix(20) { walk(k, depth: depth + 1, maxDepth: maxDepth, point: point, into: &out) }
    }

    private static func frame(of el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef)
        AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef)
        guard let posRef, let sizeRef else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &p)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &s)
        guard s.width > 1, s.height > 1 else { return nil }
        return CGRect(origin: p, size: s)
    }

    /// 拿到光标下那一层真正的元素：覆盖层挡着的时候按“下一层是哪个窗口”去它的 AX 树里找
    /// 光标底下那个窗口的屏幕矩形（全局坐标、左上原点、不含自己）
    static func windowRect(at point: CGPoint) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pidN = info[kCGWindowOwnerPID as String] as? Int32, pidN != getpid() else { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"] else { continue }
            let r = CGRect(x: x, y: y, width: w, height: h)
            if r.contains(point) { return r }
        }
        return nil
    }

    private static func elementAt(_ point: CGPoint) -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &hit) == .success,
           let hit {
            var pid: pid_t = 0
            AXUIElementGetPid(hit, &pid)
            if pid != getpid() { return hit }
        }
        return elementByWindowScan(point)
    }

    private static func elementByWindowScan(_ point: CGPoint) -> AXUIElement? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pidN = info[kCGWindowOwnerPID as String] as? Int32, pidN != getpid() else { continue }
            guard let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"] else { continue }
            guard point.x >= x, point.x <= x + w, point.y >= y, point.y <= y + h else { continue }
            let app = AXUIElementCreateApplication(pidN)
            AXUIElementSetMessagingTimeout(app, 0.4)
            var winsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &winsRef) == .success,
                  let wins = winsRef as? [AXUIElement] else { continue }
            for win in wins {
                guard let wr = frame(of: win),
                      abs(wr.minX - x) < 6, abs(wr.minY - y) < 6, abs(wr.width - w) < 6 else { continue }
                if let leaf = deepestElement(in: win, at: point, budget: 900) { return leaf }
            }
        }
        return nil
    }

    /// 在窗口的 AX 树里找最深（最小）的、包含该点的子元素
    private static func deepestElement(in root: AXUIElement, at point: CGPoint, budget: Int) -> AXUIElement? {
        var left = budget
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var best: (AXUIElement, CGFloat)?
        while let (node, depth) = stack.popLast(), left > 0 {
            left -= 1
            guard depth < 24 else { continue }
            if let r = frame(of: node), r.contains(point) {
                let area = r.width * r.height
                if best == nil || area < best!.1 { best = (node, area) }
            } else if depth > 0 {
                continue      // 不含该点就不必往下钻
            }
            var kidsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &kidsRef) == .success,
               let kids = kidsRef as? [AXUIElement], !kids.isEmpty {
                for k in kids { stack.append((k, depth + 1)) }
            }
        }
        return best?.0
    }
}