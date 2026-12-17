import AppKit
import Carbon.HIToolbox
import ApplicationServices

/// 全局快捷键。
///
/// 有两条路：
/// 1. 辅助功能事件捕获（CGEventTap）——能拿到 Fn+F1 这种没有修饰键的 F 键，反应也快；
///    需要"隐私与安全性 → 辅助功能"里给本 App 授权。
/// 2. Carbon RegisterEventHotKey——不需要任何权限，但无修饰键的 F 键可能被系统亮度/调度中心吃掉。
///
/// 启动时优先用 1；没授权就退回 2。两条路只会启用一条，不会重复触发。
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    struct Definition {
        let keyCode: UInt32
        let modifiers: UInt32
        let name: String
        let action: () -> Void
    }

    private var defs: [Definition] = []
    private var refs: [EventHotKeyRef] = []
    private var handlers: [UInt32: () -> Void] = [:]
    private var nextID: UInt32 = 1
    private var handlerInstalled = false

    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?

    private(set) var failedNames: [String] = []
    private(set) var registeredNames: [String] = []
    private(set) var mode: String = "未启用"

    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// 弹系统授权引导（只做引导，不会自己加权限）
    static func promptAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    // MARK: - 启用 / 停用

    func apply(_ definitions: [Definition]) {
        unregisterAll()
        defs = definitions
        if Self.accessibilityTrusted, installTap() {
            mode = "辅助功能事件捕获"
            registeredNames = definitions.map(\.name)
            failedNames = []
        } else {
            mode = "Carbon 热键"
            installCarbon(definitions)
        }
    }

    func unregisterAll() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        handlers.removeAll()
        registeredNames.removeAll()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let tapSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), tapSource, .commonModes)
        }
        tap = nil
        tapSource = nil
        mode = "未启用"
    }

    // MARK: - 路线 1：CGEventTap

    private func installTap() -> Bool {
        let mask: CGEventMask = 1 << CGEventType.keyDown.rawValue
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let center = Unmanaged<HotKeyCenter>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                center.reenable()
                return Unmanaged.passUnretained(event)
            }
            return center.handle(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }

        tap = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        tapSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    private func reenable() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
        Log.write("事件捕获被系统暂停，已重新启用")
    }

    private func handle(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        // 只认按下，忽略长按自动重复
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            return Unmanaged.passUnretained(event)
        }
        let code = UInt32(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        var mods: UInt32 = 0
        if flags.contains(.maskCommand) { mods |= UInt32(cmdKey) }
        if flags.contains(.maskShift) { mods |= UInt32(shiftKey) }
        if flags.contains(.maskAlternate) { mods |= UInt32(optionKey) }
        if flags.contains(.maskControl) { mods |= UInt32(controlKey) }

        if ProcessInfo.processInfo.environment["SNIPSPOT_TRACE"] != nil {
            Log.write("收到按键 keyCode=\(code) mods=\(mods) flags=\(flags.rawValue)")
        }
        for def in defs where def.keyCode == code && def.modifiers == mods {
            Log.write("热键命中：\(def.name)")
            def.action()
            return nil   // 吃掉这次按键，不再传给系统
        }
        return Unmanaged.passUnretained(event)
    }

    // MARK: - 路线 2：Carbon

    private func installCarbon(_ definitions: [Definition]) {
        if !handlerInstalled {
            handlerInstalled = true
            var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                          eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { (_, event, _) -> OSStatus in
                var hkID = EventHotKeyID()
                GetEventParameter(event,
                                  EventParamName(kEventParamDirectObject),
                                  EventParamType(typeEventHotKeyID),
                                  nil,
                                  MemoryLayout<EventHotKeyID>.size,
                                  nil,
                                  &hkID)
                HotKeyCenter.shared.fire(hkID.id)
                return noErr
            }, 1, &eventType, nil, nil)
        }
        registerCarbon(definitions)
    }

    private func registerCarbon(_ definitions: [Definition]) {
        failedNames.removeAll()
        registeredNames.removeAll()
        for def in definitions {
            let id = nextID
            nextID += 1
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: OSType(0x53504F54), id: id) // 'SPOT'
            let status = RegisterEventHotKey(def.keyCode, def.modifiers, hotKeyID,
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                refs.append(ref)
                handlers[id] = def.action
                registeredNames.append(def.name)
            } else {
                failedNames.append(def.name)
            }
        }
    }

    fileprivate func fire(_ id: UInt32) {
        if let action = handlers[id] {
            Log.write("热键命中（Carbon 通道）")
            action()
        }
    }
}

enum KeyCode {
    static let f1: UInt32 = 122
    static let f3: UInt32 = 99
    static let s: UInt32 = 1
    static let p: UInt32 = 35
    static let t: UInt32 = 17
    static let r: UInt32 = 15
}

enum Mods {
    static let none: UInt32 = 0
    static let cmd = UInt32(cmdKey)
    static let shift = UInt32(shiftKey)
    static let option = UInt32(optionKey)
}

/// 极简事件日志：~/Library/Application Support/SnipSpot/events.log
/// 排查"点了没反应"的时候直接看这个文件。
enum Log {
    static var file: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let dir = base.appendingPathComponent("SnipSpot", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("events.log")
    }

    /// 最后 n 行，诊断包用
    static func tail(_ n: Int = 20) -> String {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return "" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(n).joined(separator: "\n")
    }

    static func write(_ text: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss.SSS"
        let line = "[\(fmt.string(from: Date()))] \(text)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
            if let size = try? (FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int),
               size > 200_000 {
                try? FileManager.default.removeItem(at: file)
            }
        } else {
            try? data.write(to: file)
        }
    }
}