import AppKit

/// 菜单栏目录：哪些项、属于哪个分区、有没有快捷键。
/// 有快捷键的项永远显示（不能被设置隐藏，否则用户会以为是 bug）；
/// 没快捷键的项分组显示，可以在「设置 → 菜单栏」里整组或单项开关。
enum MenuCatalog {

    struct Item {
        let id: String
        let title: String
        /// 有全局快捷键的项：常驻菜单，不可配置
        let shortcut: String?
    }

    struct Section {
        let key: String
        let title: String
        let note: String
        let items: [Item]
        /// 有「没快捷键」的项就能配置（快捷键项照常显示，只是不能关）
        var hasConfigurable: Bool { items.contains { $0.shortcut == nil } }
    }

    static let sections: [Section] = [
        Section(key: "capture", title: "截屏", note: "全部带快捷键，常驻菜单", items: [
            Item(id: "shot", title: "截屏", shortcut: "F1"),
            Item(id: "autocopy", title: "截屏并自动复制", shortcut: "⌘F1"),
            Item(id: "quicksave", title: "自定义截屏", shortcut: "⇧F1"),
            Item(id: "ocr", title: "捕获 OCR & QR", shortcut: "⇧⌘T"),
            Item(id: "quad", title: "四点透视校正…", shortcut: "⇧⌘P"),
            Item(id: "lastregion", title: "捕获上次区域", shortcut: "⌥F1")
        ]),
        Section(key: "scroll", title: "滚动与延时", note: "没有快捷键，可自由开关", items: [
            Item(id: "scroll", title: "滚动捕获…", shortcut: nil),
            Item(id: "scrollax", title: "辅助功能权限状态 / 开启…", shortcut: nil),
            Item(id: "delay", title: "延时捕获 / 滚动捕获延时", shortcut: nil)
        ]),
        Section(key: "record", title: "录制", note: "录制区域有快捷键，另外两项可选", items: [
            Item(id: "recordregion", title: "录制区域", shortcut: "⇧⌘R"),
            Item(id: "recordscreen", title: "录制屏幕", shortcut: nil),
            Item(id: "openvideo", title: "打开视频…", shortcut: nil)
        ]),
        Section(key: "pin", title: "贴图", note: "F3 系列常驻，历史相关可选", items: [
            Item(id: "pin", title: "贴图", shortcut: "F3"),
            Item(id: "togglepins", title: "隐藏 / 显示所有贴图", shortcut: "⇧F3"),
            Item(id: "switchgroup", title: "切换到另一贴图组", shortcut: "⌘F3"),
            Item(id: "clearhistory", title: "清空截屏历史", shortcut: nil),
            Item(id: "recent", title: "最近捕获", shortcut: nil)
        ]),
        Section(key: "toggles", title: "开关", note: "常用开关，默认全开", items: [
            Item(id: "disablehotkeys", title: "禁用快捷键", shortcut: nil),
            Item(id: "hints", title: "显示屏幕提示", shortcut: nil),
            Item(id: "pinshadow", title: "贴图带阴影", shortcut: nil),
            Item(id: "recentcount", title: "最近捕获数量…", shortcut: nil)
        ]),
        Section(key: "system", title: "权限与诊断", note: "排查问题用，默认全开", items: [
            Item(id: "stdfn", title: "把 F1/F3 设为标准功能键…", shortcut: nil),
            Item(id: "diag", title: "快捷键诊断…", shortcut: nil),
            Item(id: "selfcheck", title: "自检…", shortcut: nil),
            Item(id: "perm", title: "检查屏幕录制权限…", shortcut: nil),
            Item(id: "checkupdate", title: "检查更新…", shortcut: nil),
            Item(id: "updatesettings", title: "更新设置…", shortcut: nil),
            Item(id: "about", title: "关于 SnipSpot", shortcut: nil)
        ])
    ]

    static func item(_ id: String) -> Item? {
        for s in sections { if let i = s.items.first(where: { $0.id == id }) { return i } }
        return nil
    }

    static func section(of id: String) -> Section? {
        sections.first { s in s.items.contains { $0.id == id } }
    }
}