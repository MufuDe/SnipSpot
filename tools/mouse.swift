import CoreGraphics
import Foundation

// 用法: mouse x1 y1 x2 y2 [holdSeconds]
let args = CommandLine.arguments
if args.count >= 4, args[1] == "move", let mx = Double(args[2]), let my = Double(args[3]) {
    let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                    mouseCursorPosition: CGPoint(x: mx, y: my), mouseButton: .left)
    e?.post(tap: .cghidEventTap)
    print("moved")
    exit(0)
}
guard args.count >= 5,
      let x1 = Double(args[1]), let y1 = Double(args[2]),
      let x2 = Double(args[3]), let y2 = Double(args[4]) else {
    print("usage: mouse x1 y1 x2 y2 [hold]")
    exit(1)
}
let hold = args.count > 5 ? (Double(args[5]) ?? 0) : 0

func post(_ type: CGEventType, _ p: CGPoint) {
    let e = CGEvent(mouseEventSource: nil, mouseType: type,
                    mouseCursorPosition: p, mouseButton: .left)
    e?.post(tap: .cghidEventTap)
}

post(.mouseMoved, CGPoint(x: x1, y: y1))
usleep(150_000)
post(.leftMouseDown, CGPoint(x: x1, y: y1))
usleep(80_000)
let steps = 24
for i in 1...steps {
    let t = Double(i) / Double(steps)
    post(.leftMouseDragged, CGPoint(x: x1 + (x2 - x1) * t, y: y1 + (y2 - y1) * t))
    usleep(25_000)
}
if hold > 0 { usleep(UInt32(hold * 1_000_000)) }
post(.leftMouseUp, CGPoint(x: x2, y: y2))
print("drag done")