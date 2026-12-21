import AppKit

/// 面板窗口：把键盘事件交给 controller（方向键 / 空格 / Delete 都得能用）
final class HistoryWindow: NSWindow {
    var keyHandler: ((NSEvent) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if keyHandler?(event) == true { return }
        super.keyDown(with: event)
    }
}

/// 截屏历史面板：菜单里那些小缩略图太挤，这里给一整面能看能删的墙
final class HistoryPanelController: NSWindowController, NSWindowDelegate {

    /// 点条目 → 按原来的位置贴回（走 AppDelegate，和托盘菜单同一条路）
    var onPin: ((URL) -> Void)?
    /// 面板改动了历史（删/替换/清理）→ 让托盘菜单跟着刷新，别等下次弹出来才变
    var onChanged: (() -> Void)?

    enum Filter: Int { case all = 0, original = 1, edited = 2 }

    private var filter: Filter = .all
    private let seg = NSSegmentedControl(labels: ["全部", "原图", "已标注"],
                                         trackingMode: .selectOne, target: nil, action: nil)
    private let search = NSSearchField()
    private let infoLabel = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let stack = NSStackView()
    /// 滚动区里的容器：AppKit 的 StackView 不是 flipped，直接当 documentView 会从下往上排
    private let canvas = FlippedCanvas()
    private let rail = DayRailView()
    /// 按日期分节：每节的标题 + 该节在画布里的 y（用来做右侧时间轴跳转）
    private var daySections: [(title: String, y: CGFloat)] = []
    /// 下一次 reload 完把滚动位置还原回上次看的那一段
    private var restoreScrollNext = false
    private let sortPop = NSPopUpButton(frame: .zero, pullsDown: false)
    private let tagChips = NSStackView()
    private let addTagButton = NSButton(frame: .zero)
    private let manageButton = NSButton(frame: .zero)
    private let policyButton = NSButton(frame: .zero)
    private var tagWatcher: TagPopWatcher?
    /// 最近搜索的延迟记录（连着敲字时只记最终那串）
    private var noteRecentTimer: Timer?
    /// 当前标签筛选（nil = 不过滤）
    /// 多标签筛选：多个标签取交集（同时带这几个标签才留下）
    private var tagFilters: Set<String> = Set(Settings.historyTags)
    /// 下拉里实际列出的标签（顺序和下标对应）
    private var tagOptions: [String] = []
    private let orphanLabel = NSTextField(labelWithString: "")
    private var orphanButton: NSButton!

    /// 当前列表（和屏幕上那批行的顺序一一对应）
    private var rows: [HistoryRowView] = []
    private var urls: [URL] = []
    /// 选中下标；focus 是键盘光标那一行
    private var selected = Set<Int>()
    private var focus: Int = -1

    convenience init() {
        let win = HistoryWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 620),
                                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                backing: .buffered, defer: false)
        win.title = "截屏历史"
        win.minSize = NSSize(width: 420, height: 340)
        self.init(window: win)
        win.delegate = self
        filter = Filter(rawValue: Settings.historyFilter) ?? .all
        build()
        seg.selectedSegment = filter.rawValue
        search.stringValue = Settings.historySearch
        if !win.setFrameUsingName("HistoryPanel") {
            win.center()
        }
        win.setFrameAutosaveName("HistoryPanel")
        reload()
        win.keyHandler = { [weak self] event in
            self?.handleKey(event) ?? false
        }
    }

    // MARK: - 界面

    private func build() {
        guard let win = window, let content = win.contentView else { return }

        let top = NSView()
        top.translatesAutoresizingMaskIntoConstraints = false

        seg.target = self
        seg.action = #selector(filterChanged)
        seg.selectedSegment = 0
        seg.segmentStyle = .texturedRounded
        seg.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(seg)

        search.placeholderString = "搜文件名 / #标签 / 1920x1080"
        search.target = self
        search.action = #selector(searchChanged)
        search.sendsSearchStringImmediately = true
        search.controlSize = .small
        search.delegate = self
        // 放大镜点开就是最近搜过的词（NSSearchField 自带这个菜单，不用自己画）
        search.recentSearches = Settings.recentSearches
        search.maximumRecents = 5
        search.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(search)

        let openFolder = NSButton(title: "打开文件夹", target: self,
                                  action: #selector(openFolder))
        openFolder.bezelStyle = .rounded
        openFolder.controlSize = .small
        openFolder.translatesAutoresizingMaskIntoConstraints = false
        top.addSubview(openFolder)

        content.addSubview(top)

        stack.orientation = .vertical
        stack.spacing = 2
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: canvas.topAnchor),
            stack.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: canvas.bottomAnchor)
        ])

        let tagRow = NSView()
        tagRow.translatesAutoresizingMaskIntoConstraints = false
        let tagHint = NSTextField(labelWithString: "按标签筛")
        tagHint.font = NSFont.systemFont(ofSize: 11)
        tagHint.textColor = .tertiaryLabelColor
        tagHint.translatesAutoresizingMaskIntoConstraints = false
        tagRow.addSubview(tagHint)

        tagChips.orientation = .horizontal
        tagChips.spacing = 4
        tagChips.alignment = .centerY
        tagChips.translatesAutoresizingMaskIntoConstraints = false
        tagRow.addSubview(tagChips)

        addTagButton.title = "＋ 标签"
        addTagButton.controlSize = .small
        addTagButton.font = NSFont.systemFont(ofSize: 11)
        addTagButton.bezelStyle = .inline
        addTagButton.target = self
        addTagButton.action = #selector(showTagPicker(_:))
        addTagButton.translatesAutoresizingMaskIntoConstraints = false
        tagRow.addSubview(addTagButton)

        manageButton.title = "管理…"
        manageButton.controlSize = .small
        manageButton.font = NSFont.systemFont(ofSize: 11)
        manageButton.bezelStyle = .inline
        manageButton.target = self
        manageButton.action = #selector(menuManageTags)
        manageButton.translatesAutoresizingMaskIntoConstraints = false
        tagRow.addSubview(manageButton)

        NSLayoutConstraint.activate([
            tagHint.leadingAnchor.constraint(equalTo: tagRow.leadingAnchor),
            tagHint.centerYAnchor.constraint(equalTo: tagRow.centerYAnchor),
            tagChips.leadingAnchor.constraint(equalTo: tagHint.trailingAnchor, constant: 8),
            tagChips.centerYAnchor.constraint(equalTo: tagRow.centerYAnchor),
            addTagButton.leadingAnchor.constraint(equalTo: tagChips.trailingAnchor, constant: 6),
            addTagButton.centerYAnchor.constraint(equalTo: tagRow.centerYAnchor),
            manageButton.leadingAnchor.constraint(equalTo: addTagButton.trailingAnchor, constant: 6),
            manageButton.centerYAnchor.constraint(equalTo: tagRow.centerYAnchor),
            manageButton.trailingAnchor.constraint(lessThanOrEqualTo: tagRow.trailingAnchor)
        ])
        content.addSubview(tagRow)

        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        canvas.onDropFiles = { [weak self] urls in
            guard let self else { return 0 }
            let n = History.importFiles(urls)
            if n > 0 {
                Toast.show(n > 1 ? "拖进来 \(n) 张" : "拖进来 1 张")
                self.reload()
                self.onChanged?()
            } else {
                Toast.show("这几张没读出来")
            }
            return n
        }
        canvas.onEmptyDoubleClick = { [weak self] in
            guard let self else { return }
            NSWorkspace.shared.open(History.directory)
        }
        canvas.onScroll = { [weak self] in self?.beginScrolling() }
        scroll.documentView = canvas
        content.addSubview(scroll)

        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.onPick = { [weak self] i in self?.jumpToDay(i) }
        content.addSubview(rail)

        let bottom = NSView()
        bottom.translatesAutoresizingMaskIntoConstraints = false

        sortPop.addItems(withTitles: ["时间 新→旧", "时间 旧→新", "大小 大→小", "大小 小→大", "名称"])
        sortPop.selectItem(at: Settings.historySort)
        sortPop.controlSize = .small
        sortPop.font = NSFont.systemFont(ofSize: 11)
        sortPop.target = self
        sortPop.action = #selector(sortChanged)
        sortPop.translatesAutoresizingMaskIntoConstraints = false
        bottom.addSubview(sortPop)

        infoLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.translatesAutoresizingMaskIntoConstraints = false
        bottom.addSubview(infoLabel)

        orphanLabel.font = NSFont.systemFont(ofSize: 11.5)
        orphanLabel.textColor = .secondaryLabelColor
        orphanLabel.translatesAutoresizingMaskIntoConstraints = false
        bottom.addSubview(orphanLabel)

        policyButton.title = "清理规则…"
        policyButton.bezelStyle = .rounded
        policyButton.controlSize = .small
        policyButton.target = self
        policyButton.action = #selector(menuCleanupPolicy)
        policyButton.translatesAutoresizingMaskIntoConstraints = false
        bottom.addSubview(policyButton)

        orphanButton = NSButton(title: "清理孤立备份", target: self, action: #selector(cleanOrphans))
        orphanButton.bezelStyle = .rounded
        orphanButton.controlSize = .small
        orphanButton.translatesAutoresizingMaskIntoConstraints = false
        bottom.addSubview(orphanButton)
        content.addSubview(bottom)

        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            top.heightAnchor.constraint(equalToConstant: 24),

            seg.leadingAnchor.constraint(equalTo: top.leadingAnchor),
            seg.centerYAnchor.constraint(equalTo: top.centerYAnchor),
            search.leadingAnchor.constraint(equalTo: seg.trailingAnchor, constant: 10),
            search.centerYAnchor.constraint(equalTo: top.centerYAnchor),
            search.widthAnchor.constraint(greaterThanOrEqualToConstant: 172),
            openFolder.leadingAnchor.constraint(equalTo: search.trailingAnchor, constant: 8),
            openFolder.trailingAnchor.constraint(equalTo: top.trailingAnchor),
            openFolder.centerYAnchor.constraint(equalTo: top.centerYAnchor),

            tagRow.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6),
            tagRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            tagRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            tagRow.heightAnchor.constraint(equalToConstant: 20),

            scroll.topAnchor.constraint(equalTo: tagRow.bottomAnchor, constant: 6),
            // 行里缩略图固定从 12 起画；offset 2 + 12 = 14，正好压在顶栏分段控件的左缘上
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: rail.leadingAnchor, constant: -2),
            scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -8),

            rail.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -6),
            rail.topAnchor.constraint(equalTo: scroll.topAnchor),
            rail.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            rail.widthAnchor.constraint(equalToConstant: 10),

            bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            bottom.heightAnchor.constraint(equalToConstant: 26),
            bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),

            sortPop.leadingAnchor.constraint(equalTo: bottom.leadingAnchor),
            sortPop.centerYAnchor.constraint(equalTo: bottom.centerYAnchor),
            sortPop.widthAnchor.constraint(equalToConstant: 118),
            infoLabel.leadingAnchor.constraint(equalTo: sortPop.trailingAnchor, constant: 10),
            infoLabel.centerYAnchor.constraint(equalTo: bottom.centerYAnchor),
            orphanLabel.leadingAnchor.constraint(equalTo: infoLabel.trailingAnchor, constant: 14),
            orphanLabel.centerYAnchor.constraint(equalTo: bottom.centerYAnchor),
            orphanButton.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            orphanButton.centerYAnchor.constraint(equalTo: bottom.centerYAnchor),
            policyButton.trailingAnchor.constraint(equalTo: orphanButton.leadingAnchor, constant: -8),
            policyButton.centerYAnchor.constraint(equalTo: bottom.centerYAnchor)
        ])

        canvas.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
    }

    // MARK: - 数据

    /// 「1920x1080」这种写法拆成宽高（x / × / * / 空格都认），不是这个形状就返回 nil
    static func sizeQuery(_ text: String) -> (Int, Int)? {
        var t = text.lowercased()
        for sep in ["×", "*", " ", "＊"] { t = t.replacingOccurrences(of: sep, with: "x") }
        let parts = t.split(separator: "x", omittingEmptySubsequences: true)
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else { return nil }
        return (w, h)
    }

    /// 搜索框里的词：`#标签` 只按标签找、`1920x1080` 只按尺寸找、其余按文件名/尺寸/日期
    private func matches(_ url: URL, info: CaptureThumbnail.Info?, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let q = query.lowercased()

        // #标签：只看标签，不看文件名
        if q.hasPrefix("#") {
            let want = q.dropFirst().trimmingCharacters(in: .whitespaces)
            guard !want.isEmpty else { return true }
            return PinRecords.tags(url.lastPathComponent).contains { $0.lowercased().contains(want) }
        }

        // 1920x1080：只看尺寸，宽高都要对上
        if let (w, h) = HistoryPanelController.sizeQuery(q) {
            guard let info else { return false }
            return info.width == w && info.height == h
        }
        let name = url.lastPathComponent.lowercased()
        let size = info.map { "\($0.width) × \($0.height)" } ?? ""
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? Date()
        return name.contains(q) || size.contains(q) || fmt.string(from: date).contains(q)
    }

    /// 当前筛选 + 搜索下要显示的条目
    func visibleFiles() -> [URL] {
        let all = History.files()
        let q = search.stringValue.trimmingCharacters(in: .whitespaces)
        var list = all
        switch filter {
        case .all: break
        case .original: list = all.filter { PinRecords.get($0.lastPathComponent)?.edited != true }
        case .edited: list = all.filter { PinRecords.get($0.lastPathComponent)?.edited == true }
        }
        if !q.isEmpty {
            // 空格拆词，每个词各自按规则判断，全部命中才留下（「#项目A 1920x1080」这种叠加）
            let tokens = q.split(whereSeparator: { $0 == " " || $0 == "\u{3000}" || $0 == "\t" })
                          .map(String.init)
                          .filter { !$0.isEmpty }
            list = list.filter { url in
                let info = CaptureThumbnail.load(url: url)
                return tokens.allSatisfy { matches(url, info: info, query: $0) }
            }
        }
        if !tagFilters.isEmpty {
            let need = tagFilters
            list = list.filter { need.isSubset(of: Set(PinRecords.tags($0.lastPathComponent))) }
        }
        return sortFiles(list)
    }

    /// chips 行：每个在筛的标签一颗可点掉的块；「＋ 标签」菜单里勾选全部标签
    private func refreshTags() {
        let all = PinRecords.allTags()
        tagOptions = all
        // 正在筛但已经被删干净的标签也留着（标「已无」），否则筛着筛着会莫名变回全部
        for t in tagFilters where !all.contains(t) { tagOptions.append(t) }
        addTagButton.isEnabled = !tagOptions.isEmpty
        addTagButton.title = tagOptions.isEmpty ? "还没有标签" : "＋ 标签"

        for v in tagChips.arrangedSubviews {
            tagChips.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let ordered = tagOptions.filter { tagFilters.contains($0) }
        let shown = ordered.prefix(4)
        for t in shown {
            let b = NSButton(title: "\(t)  ✕", target: self, action: #selector(removeChip(_:)))
            b.controlSize = .small
            b.font = NSFont.systemFont(ofSize: 11)
            b.bezelStyle = .roundRect
            b.contentTintColor = TagPalette.color(for: t)
            b.identifier = NSUserInterfaceItemIdentifier(t)
            tagChips.addArrangedSubview(b)
        }
        if ordered.count > shown.count {
            let more = NSButton(title: "+\(ordered.count - shown.count)",
                                target: self, action: #selector(removeAllChips(_:)))
            more.controlSize = .small
            more.font = NSFont.systemFont(ofSize: 11)
            more.bezelStyle = .roundRect
            more.toolTip = "还有 \(ordered.count - shown.count) 个标签在筛，点一下全清"
            tagChips.addArrangedSubview(more)
        }
    }

    @objc private func removeChip(_ sender: NSButton) {
        guard let t = sender.identifier?.rawValue else { return }
        tagFilters.remove(t)
        saveTagFilters()
        reload()
    }

    @objc private func removeAllChips(_ sender: NSButton) {
        tagFilters.removeAll()
        saveTagFilters()
        reload()
    }

    /// 「＋ 标签」：勾选式菜单，勾上就是加进筛选（取交集）
    @objc private func showTagPicker(_ sender: NSButton) {
        let menu = NSMenu()
        if tagOptions.isEmpty {
            let none = NSMenuItem(title: "还没有标签", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for t in tagOptions {
            let it = NSMenuItem(title: PinRecords.allTags().contains(t) ? t : t + "（已无）",
                                action: #selector(toggleTagFromPicker(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = t
            it.image = TagPalette.dot(TagPalette.key(for: t))
            it.state = tagFilters.contains(t) ? .on : .off
            menu.addItem(it)
        }
        if !tagFilters.isEmpty {
            menu.addItem(.separator())
            let clear = NSMenuItem(title: "清空标签筛选", action: #selector(removeAllChips(_:)), keyEquivalent: "")
            clear.target = self
            menu.addItem(clear)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func toggleTagFromPicker(_ sender: NSMenuItem) {
        guard let t = sender.representedObject as? String else { return }
        if tagFilters.contains(t) { tagFilters.remove(t) } else { tagFilters.insert(t) }
        saveTagFilters()
        reload()
    }

    private func saveTagFilters() {
        Settings.historyTags = Array(tagFilters).sorted()
    }

    /// 自检用：当前标签筛选（多标签时给第一个）
    var currentTag: String? { tagFilters.sorted().first }
    var currentTags: [String] { tagFilters.sorted() }

    /// 自检用：直接塞一组筛选标签
    func setTagsForTesting(_ tags: [String]) {
        tagFilters = Set(tags)
        saveTagFilters()
        reload()
    }

    /// 自检用：设标签筛选（nil = 全部）
    func apply(tag: String?) {
        tagFilters = tag.map { [$0] } ?? []
        reload()
    }

    /// 按当前排序偏好排（History.files() 默认是时间新→旧）
    private func sortFiles(_ list: [URL]) -> [URL] {
        func mtime(_ u: URL) -> Date {
            (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        func bytes(_ u: URL) -> Int64 {
            Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        switch Settings.historySort {
        case 1: return list.sorted { mtime($0) < mtime($1) }
        case 2: return list.sorted { bytes($0) > bytes($1) }
        case 3: return list.sorted { bytes($0) < bytes($1) }
        case 4: return list.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        default: return list.sorted { mtime($0) > mtime($1) }
        }
    }

    /// 顶栏三段上的计数：全部 / 原图 / 已标注
    private func updateSegmentLabels() {
        let all = History.files()
        let edited = all.filter { PinRecords.get($0.lastPathComponent)?.edited == true }.count
        let labels = ["全部 \(all.count)", "原图 \(all.count - edited)", "已标注 \(edited)"]
        for (i, t) in labels.enumerated() {
            seg.setLabel(t, forSegment: i)
            seg.setWidth(0, forSegment: i)
        }
    }

    /// 按日期分节用的小工具
    private var dayHeaders: [String: NSView] = [:]

    static func dayKey(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func dayTitle(_ d: Date) -> String {
        let cal = Calendar.current
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        let sameYear = cal.component(.year, from: d) == cal.component(.year, from: Date())
        f.dateFormat = sameYear ? "MM-dd EEE" : "yyyy-MM-dd EEE"
        let base = f.string(from: d)
        if cal.isDateInToday(d) { return "今天 · " + base }
        if cal.isDateInYesterday(d) { return "昨天 · " + base }
        return base
    }

    static func bytesText(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
    }

    /// 按天分组（顺序跟着当前排序走；同一份数据既喂标题也喂侧边时间轴）
    func dayGroups(_ list: [URL]) -> [(key: String, title: String, count: Int, bytes: Int64)] {
        var order: [String] = []
        var map: [String: (date: Date, count: Int, bytes: Int64)] = [:]
        for url in list {
            let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date()
            let b = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            let k = Self.dayKey(d)
            var e = map[k] ?? (d, 0, 0)
            e.count += 1; e.bytes += b
            map[k] = e
            if !order.contains(k) { order.append(k) }
        }
        return order.map { k in
            let m = map[k]!
            return (k, Self.dayTitle(m.date), m.count, m.bytes)
        }
    }

    /// 自检用：当前列表分成几天、每节标题与条数
    /// 自检用：模拟在搜索框里按 Esc，返回清空后的内容
    func debugEscSearch(_ typed: String) -> String {
        search.stringValue = typed
        _ = control(search, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        return search.stringValue
    }

    /// 自检用：拿一条真实文件按 query 判断命不命中
    func debugMatch(_ url: URL, query: String) -> Bool {
        let info = CaptureThumbnail.load(url: url)
        let tokens = query.split(whereSeparator: { $0 == " " || $0 == "\u{3000}" || $0 == "\t" })
                          .map(String.init)
                          .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy { matches(url, info: info, query: $0) }
    }

    /// 自检用：顶栏分段控件左缘 vs 列表里缩略图左缘（窗口坐标，应相等）
    func debugAlign() -> (seg: CGFloat, row: CGFloat) {
        window?.contentView?.layoutSubtreeIfNeeded()
        let segX = seg.convert(seg.bounds, to: nil).minX
        let rowX = scroll.convert(scroll.bounds, to: nil).minX + 12
        return (segX, rowX)
    }

    func debugDayGroups() -> [String] {
        dayGroups(visibleFiles()).map { "\($0.title)｜\($0.count) 张｜\(Self.bytesText($0.bytes))" }
    }

    /// 打开面板前调一下：下次 reload 完把滚动位置还原
    func armScrollRestore() {
        restoreScrollNext = true
    }

    /// 侧边时间轴点了某一天：把那一天的小标题顶到可视区最上面
    private func jumpToDay(_ i: Int) {
        guard daySections.indices.contains(i) else { return }
        let y = daySections[i].y
        let viewH = scroll.contentView.bounds.height
        let maxY = max(0, canvas.frame.height - viewH)
        let target = min(maxY, max(0, y - 4))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(scroll.contentView)
        HistoryRowView.hoverAllowed = false
        beginScrolling()
        Toast.show("跳到 " + daySections[i].title)
    }

    /// 把每天小标题的位置算出来喂给时间轴
    private func syncRail() {
        stack.layoutSubtreeIfNeeded()
        canvas.layoutSubtreeIfNeeded()
        daySections.removeAll()
        for (key, head) in dayHeaders {
            let r = head.convert(head.bounds, to: canvas)
            daySections.append((title: (head as? DayHeaderView)?.titleText ?? key, y: r.minY))
        }
        daySections.sort { $0.y < $1.y }
        rail.days = daySections.map { $0.title }
        rail.contentHeight = canvas.frame.height
        rail.viewportHeight = scroll.contentView.bounds.height
        rail.needsDisplay = true

        if restoreScrollNext {
            restoreScrollNext = false
            let y = CGFloat(Settings.historyScrollY)
            let maxY = max(0, canvas.frame.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(maxY, max(0, y))))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func reload() {
        guard isWindowLoaded, window != nil else { return }
        updateSegmentLabels()
        refreshTags()
        hidePreview()
        let keep = Set(urls.enumerated().filter { selected.contains($0.offset) }
                        .map { $0.element.path })
        dayHeaders.removeAll()
        for v in stack.arrangedSubviews {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        rows.removeAll()
        urls.removeAll()
        selected.removeAll()

        let list = visibleFiles()
        if list.isEmpty {
            let filtered = !search.stringValue.isEmpty || filter != .all
            let box = NSView()
            box.translatesAutoresizingMaskIntoConstraints = false
            let empty = NSTextField(labelWithString: search.stringValue.isEmpty
                                    ? (filter == .original ? "这里没有未标注的原图"
                                       : (filter == .edited ? "还没有标注过的截屏" : "这里还没有截屏"))
                                    : "没有匹配的截屏")
            empty.textColor = .tertiaryLabelColor
            empty.font = NSFont.systemFont(ofSize: 13)
            empty.alignment = .center
            empty.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(empty)
            NSLayoutConstraint.activate([
                empty.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                empty.topAnchor.constraint(equalTo: box.topAnchor, constant: 54)
            ])
            if filtered {
                let hint = NSTextField(labelWithString: search.stringValue.isEmpty
                                       ? "换个筛选，或者回到「全部」看看"
                                       : "换个词试试，或者清掉搜索条件")
                hint.textColor = .quaternaryLabelColor
                hint.font = NSFont.systemFont(ofSize: 11.5)
                hint.alignment = .center
                hint.translatesAutoresizingMaskIntoConstraints = false
                box.addSubview(hint)
                let back = NSButton(title: "回到全部", target: self, action: #selector(resetFilterAndSearch))
                back.bezelStyle = .rounded
                back.controlSize = .small
                back.translatesAutoresizingMaskIntoConstraints = false
                box.addSubview(back)
                NSLayoutConstraint.activate([
                    hint.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                    hint.topAnchor.constraint(equalTo: empty.bottomAnchor, constant: 6),
                    back.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                    back.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 12)
                ])
            }
            stack.addArrangedSubview(box)
            box.heightAnchor.constraint(equalToConstant: 170).isActive = true
            box.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "MM-dd HH:mm:ss"
        // 先按天统计一遍（标题上要写「今天 · 12-18 周五」+「12 张 · 8.3 MB」）
        let groups = dayGroups(list)
        var statOf: [String: (title: String, count: Int, bytes: Int64)] = [:]
        for g in groups { statOf[g.key] = (g.title, g.count, g.bytes) }
        var dateOf: [String: Date] = [:]
        for url in list {
            dateOf[url.path] = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date()
        }
        daySections.removeAll()
        var lastDayKey = ""
        for url in list {
            let info = CaptureThumbnail.load(url: url)
            let date = dateOf[url.path] ?? Date()
            let dk = Self.dayKey(date)
            if dk != lastDayKey {
                lastDayKey = dk
                let st = statOf[dk] ?? (Self.dayTitle(date), 0, 0)
                let head = DayHeaderView(title: st.title,
                                         detail: "\(st.count) 张 · \(Self.bytesText(st.bytes))")
                stack.addArrangedSubview(head)
                head.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
                head.heightAnchor.constraint(equalToConstant: 26).isActive = true
                dayHeaders[dk] = head
            }
            let sizeText = info.map { "\($0.width) × \($0.height)" } ?? "图片"
            let edited = PinRecords.get(url.lastPathComponent)?.edited == true
            let hasBackup = FileManager.default.fileExists(
                atPath: History.originalsDirectory.appendingPathComponent(url.lastPathComponent).path)
            let row = HistoryRowView(thumb: info?.image, ratio: info?.aspect,
                                     title: "\(sizeText)   \(fmt.string(from: date))",
                                     subtitle: edited
                                        ? (hasBackup ? "已标注 · 有原图备份" : "已标注")
                                        : "原图",
                                     edited: edited,
                                     tags: PinRecords.tags(url.lastPathComponent))
            let index = urls.count
            row.onClick = { [weak self] shift, command in
                if command { self?.toggle(index) } else { self?.select(index, extend: shift) }
            }
            row.onHover = { [weak self] inside in
                self?.hoverChanged(url, inside: inside)
            }
            row.dragURLs = { [weak self] in
                guard let self else { return [url] }
                return self.selected.contains(index) ? self.selectedFiles() : [url]
            }
            row.onRightClick = { [weak self, weak row] point in
                guard let self, let row else { return }
                if !self.selected.contains(index) { self.select(index, extend: false) }
                self.showMenu(for: url, at: point, in: row)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
            row.heightAnchor.constraint(equalToConstant: 64).isActive = true
            rows.append(row)
            urls.append(url)
            if keep.contains(url.path) {
                selected.insert(index)
                row.isSelected = true
            }
        }
        if focus >= urls.count { focus = urls.count - 1 }
        infoLabel.stringValue = "\(list.count) 条 · \(History.sizeText())"
        refreshOrphans()
        needsKeyWindowHint()
        syncRail()
    }

    /// 启动时窗口还没 key，先把第一行当光标位，按方向键就能动
    private func needsKeyWindowHint() {
        if focus < 0, !urls.isEmpty { focus = 0 }
    }

    private func refreshOrphans() {
        let n = History.orphanBackups().count
        orphanLabel.stringValue = n == 0 ? "没有孤立的原图备份" : "有 \(n) 份原图备份找不到对应历史"
        orphanButton.isEnabled = n > 0
    }

    // MARK: - 悬停预览

    private var previewPanel: NSPanel?
    private var previewWork: DispatchWorkItem?

    /// 悬停 0.8 秒弹原尺寸预览（最大不超过屏幕 70%），移开就收
    private func hoverChanged(_ url: URL, inside: Bool) {
        previewWork?.cancel()
        if !inside {
            hidePreview()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.showPreview(url)
        }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func showPreview(_ url: URL) {
        guard let img = NSImage(contentsOf: url), let screen = window?.screen ?? NSScreen.main else { return }
        let maxW = screen.visibleFrame.width * 0.7
        let maxH = screen.visibleFrame.height * 0.7
        let size = img.size
        guard size.width > 0, size.height > 0 else { return }
        let k = min(1, min(maxW / size.width, maxH / size.height))
        let w = max(80, size.width * k), h = max(60, size.height * k)

        let panel = previewPanel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isOpaque = true
            p.backgroundColor = .black
            p.hasShadow = true
            p.level = .floating
            p.ignoresMouseEvents = true
            p.isReleasedWhenClosed = false
            let iv = NSImageView()
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.autoresizingMask = [.width, .height]
            p.contentView = iv
            previewPanel = p
            return p
        }()
        (panel.contentView as? NSImageView)?.image = img

        // 跟着鼠标，但不出屏幕
        let mouse = NSEvent.mouseLocation
        var x = mouse.x + 22
        var y = mouse.y - h - 22
        let vf = screen.visibleFrame
        if x + w > vf.maxX { x = mouse.x - w - 22 }
        if y < vf.minY { y = mouse.y + 22 }
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        panel.orderFront(nil)
    }

    private func hidePreview() {
        previewWork?.cancel()
        previewPanel?.orderOut(nil)
    }

    /// 滚动期间：不给悬停高亮、弹着的预览收起来；停手 0.35s 恢复
    private var scrollSettle: DispatchWorkItem?

    private func beginScrolling() {
        HistoryRowView.hoverAllowed = false
        rows.forEach { $0.needsDisplay = true }
        hidePreview()
        scrollSettle?.cancel()
        let w = DispatchWorkItem { [weak self] in
            HistoryRowView.hoverAllowed = true
            self?.rows.forEach { $0.needsDisplay = true }
            if let self {
                Settings.historyScrollY = Double(self.scroll.contentView.bounds.origin.y)
            }
        }
        scrollSettle = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    // MARK: - 选择与键盘

    private func select(_ index: Int, extend: Bool) {
        guard urls.indices.contains(index) else { return }
        if extend, focus >= 0, focus < urls.count {
            let lo = min(focus, index), hi = max(focus, index)
            selected = Set(lo...hi)
        } else {
            selected = [index]
        }
        focus = index
        applySelectionVisuals()
        refreshCountHint()
    }

    /// ⌘/Ctrl 单击：加选 / 取消这一行
    private func toggle(_ index: Int) {
        guard urls.indices.contains(index) else { return }
        if selected.contains(index) { selected.remove(index) } else { selected.insert(index) }
        focus = index
        applySelectionVisuals()
        refreshCountHint()
    }

    /// 反选：选中的取消，没选中的选中
    private func invertSelection() {
        guard !urls.isEmpty else { return }
        selected = Set(0..<urls.count).subtracting(selected)
        if focus < 0, let first = selected.min() { focus = first }
        applySelectionVisuals()
        refreshCountHint()
    }

    /// 底栏在多选时补一句「已选 N 条 · 共 X MB · 最早 … 最新 …」
    private func refreshCountHint() {
        let base = infoLabel.stringValue.components(separatedBy: "   ·   已选").first ?? ""
        let files = selectedFiles()
        guard files.count > 1 else {
            infoLabel.stringValue = base
            return
        }
        let bytes = files.reduce(Int64(0)) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        let dates = files.compactMap {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        var extra = "\(base)   ·   已选 \(files.count) 条 · 共 "
            + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        if let lo = dates.min(), let hi = dates.max() {
            extra += "   ·   \(fmt.string(from: lo)) → \(fmt.string(from: hi))"
        }
        infoLabel.stringValue = extra
    }

    private func applySelectionVisuals() {
        for (i, row) in rows.enumerated() { row.isSelected = selected.contains(i) }
        refreshCountHint()
    }

    private func scrollToFocus() {
        guard rows.indices.contains(focus) else { return }
        rows[focus].scrollToVisible(rows[focus].bounds)
    }

    /// 方向键移动、空格/回车贴回、Delete 删、⌘A 全选
    private func handleKey(_ event: NSEvent) -> Bool {
        guard !urls.isEmpty else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 126:   // ↑
            focus = max(0, focus - 1)
            select(focus, extend: mods.contains(.shift))
            scrollToFocus()
            return true
        case 125:   // ↓
            focus = min(urls.count - 1, focus + 1)
            select(focus, extend: mods.contains(.shift))
            scrollToFocus()
            return true
        case 49, 36:   // 空格 / 回车
            if urls.indices.contains(focus) { onPin?(urls[focus]) }
            return true
        case 51, 117:   // Delete / Forward Delete
            if mods.contains(.command) || mods.contains(.option) { deleteSelected() } else { deleteSelected() }
            return true
        default:
            if event.charactersIgnoringModifiers?.lowercased() == "o", mods.contains(.command) {
                NSWorkspace.shared.open(History.directory)
                return true
            }
            if event.charactersIgnoringModifiers?.lowercased() == "i", mods.contains(.command) {
                invertSelection()
                return true
            }
            if event.charactersIgnoringModifiers?.lowercased() == "a", mods.contains(.command) {
                selected = Set(0..<urls.count)
                applySelectionVisuals()
                return true
            }
            return false
        }
    }

    // MARK: - 动作

    @objc private func filterChanged() {
        apply(filter: Filter(rawValue: seg.selectedSegment) ?? .all)
    }

    @objc private func sortChanged() {
        apply(sort: sortPop.indexOfSelectedItem)
    }

    /// 切排序（自检也走这里）
    func apply(sort index: Int) {
        Settings.historySort = index
        sortPop.selectItem(at: Settings.historySort)
        reload()
    }

    /// 自检用：当前排序序号
    var currentSort: Int { Settings.historySort }

    @objc private func searchChanged() {
        Settings.historySearch = search.stringValue
        reload()
        noteRecentLater(search.stringValue)
    }

    /// 想一会儿再记：连续敲字时不要每条前缀都塞进最近搜索
    private func noteRecentLater(_ text: String) {
        noteRecentTimer?.invalidate()
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let t = Timer(timeInterval: 0.9, repeats: false) { [weak self] _ in
            Settings.noteSearch(text)
            self?.search.recentSearches = Settings.recentSearches
        }
        noteRecentTimer = t
        RunLoop.main.add(t, forMode: .common)
    }

    /// 设搜索词并刷新（自检走这里）
    func apply(search text: String) {
        search.stringValue = text
        Settings.historySearch = text
        reload()
    }

    /// 自检用：当前筛选与搜索词（界面上看到的那两个值）
    var currentFilter: Filter { filter }
    var currentSearch: String { search.stringValue }

    /// 选中某一行（自检走这里；extend = 按住 shift 连选）
    func selectRow(_ index: Int, extend: Bool) {
        select(index, extend: extend)
    }

    /// 当前选中的文件（自检用来核对连选范围）
    func selectedURLs() -> [URL] {
        selected.sorted().compactMap { urls.indices.contains($0) ? urls[$0] : nil }
    }

    /// 切筛选并刷新（自检也走这里，保证测的就是界面走的那条路）
    func apply(filter f: Filter) {
        filter = f
        seg.selectedSegment = f.rawValue
        Settings.historyFilter = f.rawValue
        reload()
    }

    /// 空状态里的「回到全部」：筛选回全部、清掉搜索词
    @objc private func resetFilterAndSearch() {
        search.stringValue = ""
        Settings.historySearch = ""
        tagFilters.removeAll()
        saveTagFilters()
        apply(filter: .all)
    }

    @objc private func openFolder() {
        NSWorkspace.shared.open(History.directory)
    }

    @objc private func cleanOrphans() {
        let n = History.orphanBackups().count
        guard n > 0 else { return }
        History.pruneOriginalsForced(existing: Set(History.files().map { $0.lastPathComponent }))
        Log.write("动作：清理孤立原图备份 \(n) 份")
        Toast.show("清掉了 \(n) 份没有对应历史的原图备份")
        reload()
        onChanged?()
    }

    /// 自检用：不弹确认地删掉当前选中（只用于单条）
    func deleteSelectedForTesting() { deleteSelected() }

    /// 自检用：键盘光标位置、⌘单击切换、反选
    var focusIndex: Int { focus }
    func toggleRowForTesting(_ index: Int) { toggle(index) }
    func invertForTesting() { invertSelection() }
    /// 自检用：某一行拖出去会带哪些文件
    func dragFilesForTesting(rowIndex: Int) -> [URL] {
        guard rows.indices.contains(rowIndex) else { return [] }
        return rows[rowIndex].dragURLsForTesting()
    }

    /// 自检用：底栏文案（看「已选 N 条」有没有出现）
    var infoTextForTesting: String { infoLabel.stringValue }

    /// 删当前选中的（可能多条）；有条目带原图备份时先问一句
    private func deleteSelected() {
        let keys = selected.sorted().compactMap { urls.indices.contains($0) ? urls[$0] : nil }
        guard !keys.isEmpty else { return }
        if keys.count > 1 {
            let withBackup = keys.filter {
                FileManager.default.fileExists(
                    atPath: History.originalsDirectory.appendingPathComponent($0.lastPathComponent).path)
            }.count
            let a = NSAlert()
            a.messageText = "删掉这 \(keys.count) 条截屏？"
            a.informativeText = withBackup > 0
                ? "其中 \(withBackup) 条有原图备份，会一起删掉，删了找不回来。"
                : "删了找不回来。"
            a.addButton(withTitle: "删除")
            a.addButton(withTitle: "取消")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        let landing = selected.min() ?? 0
        var n = 0
        for url in keys where History.delete(url.lastPathComponent) { n += 1 }
        Log.write("动作：面板删除 \(n) 条截屏")
        Toast.show(n > 1 ? "删掉了 \(n) 条" : "删掉了这一条")
        reload()
        // 删完把光标落到原来那条的位置，连着删不用重新找
        if !urls.isEmpty {
            let idx = min(max(0, landing), urls.count - 1)
            select(idx, extend: false)
            scrollToFocus()
        }
        onChanged?()
    }

    private func showMenu(for url: URL, at point: NSPoint, in view: NSView) {
        let menu = NSMenu()
        let key = url.lastPathComponent
        let backup = History.originalsDirectory.appendingPathComponent(key)
        let hasBackup = FileManager.default.fileExists(atPath: backup.path)

        let invert = NSMenuItem(title: "反选（⌘I）", action: #selector(menuInvert), keyEquivalent: "")
        invert.target = self
        menu.addItem(invert)
        menu.addItem(.separator())

        let multi = selected.count > 1
        // 选中多条时，右键先给「整批」的活儿
        if !selected.isEmpty {
            let n = selected.count
            let export = NSMenuItem(title: n > 1 ? "导出选中的 \(n) 张到文件夹…" : "导出到文件夹…",
                                    action: #selector(menuExport), keyEquivalent: "")
            export.target = self
            menu.addItem(export)
            let copy = NSMenuItem(title: n > 1 ? "复制选中的 \(n) 张到剪贴板" : "复制图片到剪贴板",
                                  action: #selector(menuCopy), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
            if n > 1 {
                let stitch = NSMenuItem(title: "拼成一张长图（\(n) 张）…",
                                        action: #selector(menuStitch), keyEquivalent: "")
                stitch.target = self
                menu.addItem(stitch)
            }
            let dayCount = DayExport.days(of: selectedFiles()).count
            let pdfItem = NSMenuItem(title: dayCount > 1 ? "按天导出 PDF（\(dayCount) 天）…"
                                                        : "把这一天导出成 PDF…",
                                     action: #selector(menuDayPDF), keyEquivalent: "")
            pdfItem.target = self
            menu.addItem(pdfItem)
            let zipItem = NSMenuItem(title: dayCount > 1 ? "按天打包 zip（\(dayCount) 天）…"
                                                        : "把这一整天打包成 zip…",
                                     action: #selector(menuDayZip), keyEquivalent: "")
            zipItem.target = self
            menu.addItem(zipItem)
            menu.addItem(.separator())
        }
        if multi {
            let del = NSMenuItem(title: "删除选中的 \(selected.count) 条",
                                 action: #selector(menuDeleteSelected), keyEquivalent: "")
            del.target = self
            menu.addItem(del)
            menu.addItem(.separator())
        }
        let pin = NSMenuItem(title: "贴回屏幕", action: #selector(menuPin(_:)), keyEquivalent: "")
        pin.target = self
        pin.representedObject = url
        menu.addItem(pin)
        if hasBackup {
            let pinOriginal = NSMenuItem(title: "贴回原图（未标注）",
                                         action: #selector(menuPinOriginal(_:)), keyEquivalent: "")
            pinOriginal.target = self
            pinOriginal.representedObject = url
            menu.addItem(pinOriginal)
            let replace = NSMenuItem(title: "用原图替换这条历史（去掉标注）",
                                     action: #selector(menuReplace(_:)), keyEquivalent: "")
            replace.target = self
            replace.representedObject = url
            menu.addItem(replace)
        }
        menu.addItem(.separator())
        let reveal = NSMenuItem(title: "在 Finder 中显示", action: #selector(menuReveal(_:)),
                                keyEquivalent: "r")
        reveal.keyEquivalentModifierMask = [.command, .shift]
        reveal.target = self
        reveal.representedObject = url
        menu.addItem(reveal)

        let copyPath = NSMenuItem(title: "拷贝文件路径", action: #selector(menuCopyPath(_:)),
                                  keyEquivalent: "c")
        copyPath.keyEquivalentModifierMask = [.command, .option]
        copyPath.target = self
        copyPath.representedObject = url
        menu.addItem(copyPath)

        let rename = NSMenuItem(title: selected.count > 1 ? "重命名选中的 \(selected.count) 条…" : "重命名…",
                                action: #selector(menuRename), keyEquivalent: "")
        rename.target = self
        menu.addItem(rename)

        let tag = NSMenuItem(title: selected.count > 1 ? "给选中的 \(selected.count) 条打标签…" : "打标签…",
                             action: #selector(menuTag), keyEquivalent: "")
        tag.target = self
        menu.addItem(tag)

        // 标签子菜单：拿这行的标签直接去筛 / 从这行摘掉；标签是错的就去管理里改名合并
        let mine = PinRecords.tags(url.lastPathComponent)
        let tagMenu = NSMenu()
        if mine.isEmpty {
            let none = NSMenuItem(title: "这条还没有标签", action: nil, keyEquivalent: "")
            none.isEnabled = false
            tagMenu.addItem(none)
        } else {
            let filterSub = NSMenuItem(title: "按标签筛选", action: nil, keyEquivalent: "")
            let filterMenu = NSMenu()
            for t in mine {
                let it = NSMenuItem(title: t, action: #selector(menuFilterByTag(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = t
                filterMenu.addItem(it)
            }
            filterSub.submenu = filterMenu
            tagMenu.addItem(filterSub)

            let stripSub = NSMenuItem(title: "从选中的摘掉标签", action: nil, keyEquivalent: "")
            let stripMenu = NSMenu()
            for t in mine {
                let it = NSMenuItem(title: t, action: #selector(menuStripTag(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = t
                stripMenu.addItem(it)
            }
            stripSub.submenu = stripMenu
            tagMenu.addItem(stripSub)
            tagMenu.addItem(.separator())
        }
        let admin = NSMenuItem(title: "管理标签…", action: #selector(menuManageTags), keyEquivalent: "")
        admin.target = self
        tagMenu.addItem(admin)

        // 把标签体系本身导成 txt：换机器 / 备份时用得上（tag 0=只汇总，1=带每张图的映射）
        tagMenu.addItem(.separator())
        for (title, flag) in [("导出标签清单…", 0), ("导出标签清单（含每张图的映射）…", 1)] {
            let it = NSMenuItem(title: title, action: #selector(menuExportTags(_:)), keyEquivalent: "")
            it.target = self
            it.tag = flag
            tagMenu.addItem(it)
        }
        let imp = NSMenuItem(title: "导入标签清单…", action: #selector(menuImportTags), keyEquivalent: "")
        imp.target = self
        tagMenu.addItem(imp)
        let tagRoot = NSMenuItem(title: "标签", action: nil, keyEquivalent: "")
        tagRoot.submenu = tagMenu
        menu.addItem(tagRoot)

        // 重新压缩：默认不碰，藏在二级菜单里；已经是 JPEG/HEIC 的不再压（再压只会继续掉画质）
        if url.pathExtension.lowercased() == "png" {
            let pack = NSMenuItem(title: "重新压缩", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for (title, isJPEG) in [("转成 JPEG（质量 80）", true), ("转成 HEIC（质量 80）", false)] {
                let it = NSMenuItem(title: title, action: #selector(menuRecompress(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = url
                it.tag = isJPEG ? 1 : 0
                sub.addItem(it)
            }
            pack.submenu = sub
            menu.addItem(pack)
        } else {
            let done = NSMenuItem(title: "已是压缩格式，不再重新压缩", action: nil, keyEquivalent: "")
            done.isEnabled = false
            menu.addItem(done)
        }
        let del = NSMenuItem(title: "删除这条", action: #selector(menuDelete(_:)), keyEquivalent: "")
        del.target = self
        del.representedObject = url
        menu.addItem(del)
        menu.popUp(positioning: nil, at: point, in: view)
    }

    /// 当前选中的文件（按屏幕顺序）
    /// 多选拼长图：按当前列表顺序竖着拼，说明条 + 8pt 间距，超高自动分页
    @objc func menuStitch() {
        let files = selectedFiles()
        guard files.count > 1 else { return }
        let plan = Stitch.plan(files)
        let a = NSAlert()
        a.messageText = "把 \(files.count) 张按当前顺序竖着拼起来？"
        a.informativeText = "每张上方会加一行「文件名 · 时间」，张间留 8pt 白边；"
            + "单张最高 20000px，按现在的高度会出 \(plan.pages) 张长图。"
        a.addButton(withTitle: "放进历史")
        a.addButton(withTitle: "另存到文件夹…")
        a.addButton(withTitle: "取消")
        let r = a.runModal()
        guard r != .alertThirdButtonReturn else { return }

        let pages = Stitch.compose(files)
        guard !pages.isEmpty else {
            Toast.show("这几张读不出来了")
            return
        }

        if r == .alertSecondButtonReturn {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "存到这里"
            panel.message = "选一个文件夹，长图按 长图-1.png、长图-2.png 存进去"
            guard panel.runModal() == .OK, let dir = panel.url else { return }
            var saved = 0
            for (i, page) in pages.enumerated() {
                guard let tiff = page.image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else { continue }
                let name = pages.count > 1 ? "长图-\(i + 1).png" : "长图.png"
                let dst = uniqueURL(in: dir, name: name)
                if (try? png.write(to: dst)) != nil { saved += 1 }
            }
            Toast.show(saved > 0 ? "存了 \(saved) 张长图" : "没存成")
            return
        }

        var keys: [String] = []
        for page in pages {
            if let u = History.add(page.image) {
                PinRecords.save(u.lastPathComponent, origin: .zero, shadow: false,
                                size: NSSize(width: page.image.size.width, height: page.height),
                                edited: false)
                keys.append(u.lastPathComponent)
            }
        }
        reload()
        onChanged?()
        Toast.show(keys.isEmpty ? "没拼出来" : (pages.count > 1
            ? "拼成 \(pages.count) 张长图，已进历史"
            : "拼成 1 张长图，已进历史"))
    }

    // MARK: - 按天归档

    @objc private func menuDayPDF() {
        let days = DayExport.days(of: selectedFiles())
        guard let first = days.first else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "存到这里"
        panel.message = days.count > 1
            ? "这 \(days.count) 天各出一个 PDF，一天一个文件、每页一张图"
            : "\(first.title) 的 \(first.files.count) 张做成一个 PDF，每页一张图"
        SaveDir.apply(to: panel,
                      fallback: FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first)
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        SaveDir.note(dir)

        var made = 0, pages = 0
        for d in days {
            let dst = uniqueURL(in: dir, name: DayExport.pdfName(for: d.key))
            let p = DayExport.writePDF(d, to: dst)
            if p > 0 { made += 1; pages += p } else { try? FileManager.default.removeItem(at: dst) }
        }
        Log.write("动作：按天导出 PDF \(made) 个 · \(pages) 页 → \(dir.path)")
        Toast.show(made > 0 ? "出了 \(made) 个 PDF，共 \(pages) 页" : "没生出来，看看这几张还能不能读")
    }

    @objc private func menuDayZip() {
        let days = DayExport.days(of: selectedFiles())
        guard let first = days.first else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "存到这里"
        panel.message = days.count > 1
            ? "这 \(days.count) 天各打一个 zip"
            : "把 \(first.title) 的 \(first.files.count) 张打成一个 zip"
        SaveDir.apply(to: panel,
                      fallback: FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first)
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        SaveDir.note(dir)

        var made = 0, count = 0
        for d in days {
            let dst = uniqueURL(in: dir, name: DayExport.zipName(for: d.key))
            let n = DayExport.writeZip(d, to: dst)
            if n > 0 { made += 1; count += n } else { try? FileManager.default.removeItem(at: dst) }
        }
        Log.write("动作：按天打包 zip \(made) 个 · \(count) 张 → \(dir.path)")
        Toast.show(made > 0 ? "打了 \(made) 个 zip，共 \(count) 张" : "打包失败，检查一下磁盘权限")
    }

    private func selectedFiles() -> [URL] {
        selected.sorted().compactMap { urls.indices.contains($0) ? urls[$0] : nil }
    }

    /// 导入标签清单：先算一遍给个数，确认了才真写
    @objc func menuImportTags() {
        let panel = NSOpenPanel()
        panel.title = "导入标签清单"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.plainText]
        if let dir = Settings.lastSaveDir { panel.directoryURL = URL(fileURLWithPath: dir) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            let a = NSAlert()
            a.messageText = "读不出来"
            a.informativeText = "这个文件不是 UTF-8 文本：\(url.lastPathComponent)"
            a.addButton(withTitle: "知道了")
            a.runModal()
            return
        }
        // 换机器/换盘以后图常堆在某个文件夹里，问一句要不要把那个文件夹也算进候选
        var extra: [URL] = []
        let ask = NSAlert()
        ask.messageText = "只在本机历史里找，还是再指一个图片文件夹？"
        ask.informativeText = "图已经拷到本机某个文件夹、历史里没有的话，选后者——"
            + "会按文件名 → 差分指纹 → 均值指纹 → 尺寸+时间来认。"
        ask.addButton(withTitle: "只在历史里找")
        ask.addButton(withTitle: "再选图片文件夹…")
        ask.addButton(withTitle: "取消")
        let choice = ask.runModal()
        if choice == .alertThirdButtonReturn { return }
        if choice == .alertSecondButtonReturn {
            let dir = NSOpenPanel()
            dir.title = "选图片所在的文件夹"
            dir.canChooseDirectories = true
            dir.canChooseFiles = false
            dir.allowsMultipleSelection = false
            dir.prompt = "用这个文件夹"
            dir.message = "会往下翻 4 层，只认图片文件"
            if let last = Settings.lastSaveDir { dir.directoryURL = URL(fileURLWithPath: last) }
            guard dir.runModal() == .OK, let folder = dir.url else { return }
            extra = TagImport.images(in: folder)
            if extra.isEmpty {
                let a = NSAlert()
                a.messageText = "这个文件夹里没找到图"
                a.informativeText = "只认 png / jpg / heic / tiff / gif / bmp / webp。"
                a.addButton(withTitle: "知道了")
                a.runModal()
                return
            }
        }

        let files = History.files()
        let plan = TagImport.plan(text, files: files, extra: extra)
        guard !plan.empty || !plan.missing.isEmpty else {
            let a = NSAlert()
            a.messageText = "没什么要改的"
            a.informativeText = "配色和标签都已经是清单里的样子了。"
            a.addButton(withTitle: "好")
            a.runModal()
            return
        }
        let a = NSAlert()
        a.messageText = "导入标签清单？"
        var lines: [String] = []
        lines.append("改配色 \(plan.colors.count) 个标签")
        lines.append("改标签 \(plan.assigns.count) 张历史里的图")
        if !extra.isEmpty {
            lines.append("图片文件夹里另有 \(plan.external.count) 张对上（共扫了 \(extra.count) 张）")
        }
        if !plan.newTags.isEmpty { lines.append("其中新标签：\(plan.newTags.joined(separator: "、"))") }
        if !plan.fuzzy.isEmpty {
            let one = plan.fuzzy[0]
            lines.append("靠\(one.by)认出来 \(plan.fuzzy.count) 张：\(one.from) → \(one.to)")
        }
        if !plan.missing.isEmpty { lines.append("找不到 \(plan.missing.count) 个文件（跳过）：\(plan.missing.prefix(3).joined(separator: "、"))\(plan.missing.count > 3 ? " 等" : "")") }
        if !plan.dupNames.isEmpty { lines.append("文件夹里同名多份、分不清的 \(plan.dupNames.count) 个（跳过）：\(plan.dupNames.prefix(2).joined(separator: "、"))") }
        a.informativeText = lines.joined(separator: "\n")
        a.addButton(withTitle: "导入")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let n = TagImport.apply(plan)
        refreshTags()
        reload()
        let done = NSAlert()
        done.messageText = "导入了"
        done.informativeText = plan.external.isEmpty
            ? "配色 \(plan.colors.count) 个、标签 \(n) 张图"
            : "配色 \(plan.colors.count) 个、标签 \(n) 张图（其中 \(plan.external.count) 张来自图片文件夹）"
        done.addButton(withTitle: "好")
        // 按钮按需追加，位置记下来，别写死序号
        var saveMissingAt = -1, saveExternalAt = -1
        if !plan.missing.isEmpty || !plan.dupNames.isEmpty {
            saveMissingAt = done.buttons.count
            done.addButton(withTitle: "存下没对上的…")
        }
        if !plan.external.isEmpty {
            saveExternalAt = done.buttons.count
            done.addButton(withTitle: "存下文件夹的对照表…")
        }
        let r = done.runModal()
        let idx = r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if idx == saveMissingAt {
            let save = NSSavePanel()
            save.nameFieldStringValue = "没对上的文件.txt"
            save.allowedContentTypes = [.plainText]
            if save.runModal() == .OK, let url = save.url {
                try? plan.missingText().write(to: url, atomically: true, encoding: .utf8)
            }
        } else if idx == saveExternalAt {
            let save = NSSavePanel()
            save.nameFieldStringValue = "文件夹对上的图.txt"
            save.allowedContentTypes = [.plainText]
            if save.runModal() == .OK, let url = save.url {
                try? plan.externalText().write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }

    /// 导出标签清单（txt）：汇总表，可选再带一份「文件名 → 标签」映射
    @objc func menuExportTags(_ sender: NSMenuItem) {
        let withMapping = sender.tag == 1
        let counts = PinRecords.tagCounts()
        guard !counts.isEmpty else {
            let a = NSAlert()
            a.messageText = "还没有标签"
            a.informativeText = "先给几张截屏打上标签，再来导出。"
            a.addButton(withTitle: "知道了")
            a.runModal()
            return
        }
        let panel = NSSavePanel()
        panel.title = withMapping ? "导出标签清单（含映射）" : "导出标签清单"
        panel.nameFieldStringValue = TagExport.defaultName(withMapping: withMapping)
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.plainText]
        SaveDir.apply(to: panel, fallback: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let body = TagExport.body(counts: counts, files: History.files(), withMapping: withMapping)
        guard TagExport.write(body, to: url) else {
            let a = NSAlert()
            a.messageText = "写不出来"
            a.informativeText = "看看这个位置有没有写权限：\(url.deletingLastPathComponent().path)"
            a.addButton(withTitle: "知道了")
            a.runModal()
            return
        }
        SaveDir.note(url)
        let rows = withMapping ? TagExport.mappingLines(History.files()).count - 1 : 0
        let a = NSAlert()
        a.messageText = "导出好了"
        a.informativeText = withMapping
            ? "\(counts.count) 个标签、\(rows) 张图的映射 → \(url.lastPathComponent)"
            : "\(counts.count) 个标签 → \(url.lastPathComponent)"
        a.addButton(withTitle: "好")
        a.runModal()
    }

    /// 目标目录里重名就加 -1、-2
    private func uniqueURL(in dir: URL, name: String) -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var i = 1
        while fm.fileExists(atPath: candidate.path) {
            let n = ext.isEmpty ? "\(base)-\(i)" : "\(base)-\(i).\(ext)"
            candidate = dir.appendingPathComponent(n)
            i += 1
        }
        return candidate
    }

    @objc private func menuExport() {
        let files = selectedFiles()
        guard !files.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "导出到这里"
        panel.message = files.count > 1
            ? "把这 \(files.count) 张截屏复制到所选文件夹"
            : "把这 1 张截屏复制到所选文件夹"
        SaveDir.apply(to: panel,
                      fallback: FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first)
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let opts = askExportOptions(count: files.count)
        guard opts.go else { return }
        let ok = export(files, to: dir, manifest: opts.manifest, tagPrefix: opts.tagPrefix)
        SaveDir.note(dir)
        Log.write("动作：面板导出 \(ok)/\(files.count) 张 → \(dir.path)")
        Toast.show(ok == files.count
                   ? "导出 \(ok) 张到「\(dir.lastPathComponent)」"
                   : "导出 \(ok) 张，有 \(files.count - ok) 张失败")
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    /// 导出前的小选项：生成标签清单 / 文件名带标签前缀，默认都不勾
    private func askExportOptions(count: Int) -> (go: Bool, manifest: Bool, tagPrefix: Bool) {
        let a = NSAlert()
        a.messageText = count > 1 ? "导出这 \(count) 张" : "导出这 1 张"
        a.informativeText = "两个都是可选的，不勾就是原样复制。"
        a.addButton(withTitle: "导出")
        a.addButton(withTitle: "取消")

        let box = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 48))
        let manifest = NSButton(checkboxWithTitle: "同目录生成「标签清单.txt」（文件名 · 标签 · 标签颜色 · 尺寸 · 时间）",
                                target: nil, action: nil)
        manifest.frame = NSRect(x: 0, y: 26, width: 320, height: 18)
        manifest.state = .off
        box.addSubview(manifest)
        let prefix = NSButton(checkboxWithTitle: "文件名前面加上标签（多个标签用「_」连）",
                              target: nil, action: nil)
        prefix.frame = NSRect(x: 0, y: 4, width: 320, height: 18)
        prefix.state = .off
        box.addSubview(prefix)
        a.accessoryView = box
        guard a.runModal() == .alertFirstButtonReturn else { return (false, false, false) }
        return (true, manifest.state == .on, prefix.state == .on)
    }

    /// 把这几张拷进 dir（重名自动加 -1），返回成功张数
    /// - manifest: 同目录写一份「标签清单.txt」
    /// - tagPrefix: 文件名前面拼上标签
    @discardableResult
    func export(_ files: [URL], to dir: URL, manifest: Bool = false, tagPrefix: Bool = false) -> Int {
        var ok = 0
        var lines: [String] = ["文件名\t标签\t标签颜色\t尺寸\t修改时间"]
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"

        for src in files {
            let tags = PinRecords.tags(src.lastPathComponent)
            var name = src.lastPathComponent
            if tagPrefix, !tags.isEmpty {
                let clean = tags.map { $0.replacingOccurrences(of: "/", with: "-") }.joined(separator: "_")
                name = clean + "_" + name
            }
            let dst = uniqueURL(in: dir, name: name)
            guard (try? FileManager.default.copyItem(at: src, to: dst)) != nil else { continue }
            ok += 1
            if manifest {
                let info = CaptureThumbnail.load(url: src)
                let size = info.map { "\($0.width) × \($0.height)" } ?? "-"
                let date = (try? src.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? Date()
                let colors = tags.map { $0 + "=" + TagPalette.name(TagPalette.key(for: $0)) }.joined(separator: ",")
                lines.append("\(dst.lastPathComponent)\t\(tags.isEmpty ? "-" : tags.joined(separator: ","))\t\(tags.isEmpty ? "-" : colors)\t\(size)\t\(fmt.string(from: date))")
            }
        }
        if manifest, ok > 0 {
            let body = lines.joined(separator: "\n") + "\n"
            try? body.write(to: uniqueURL(in: dir, name: "标签清单.txt"), atomically: true, encoding: .utf8)
        }
        return ok
    }

    @objc private func menuCopy() {
        let files = selectedFiles()
        guard !files.isEmpty else { return }
        let ok = copyToPasteboard(files)
        if files.count == 1 {
            Toast.show(ok ? "图片已复制到剪贴板" : "这张图读不出来了，没能复制")
        } else {
            Toast.show(ok ? "已复制 \(files.count) 个文件的引用" : "复制失败")
        }
    }

    /// 单张给图像、多张给文件列表
    @discardableResult
    func copyToPasteboard(_ files: [URL]) -> Bool {
        guard !files.isEmpty else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        if files.count == 1 {
            guard let img = NSImage(contentsOf: files[0]) else { return false }
            pb.writeObjects([img])
            Log.write("动作：面板复制图片 \(files[0].lastPathComponent)")
            return true
        }
        pb.writeObjects(files.map { $0 as NSURL })
        Log.write("动作：面板复制 \(files.count) 张为文件列表")
        return true
    }

    @objc private func menuDeleteSelected() {
        deleteSelected()
    }

    @objc private func menuInvert() {
        invertSelection()
    }

    @objc private func menuPin(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        onPin?(url)
    }

    /// 重命名：前缀 + 原名 + 后缀，整批一起改
    @objc private func menuRename() {
        let files = selectedFiles()
        guard !files.isEmpty else { return }
        let a = NSAlert()
        a.messageText = files.count > 1 ? "重命名这 \(files.count) 条" : "重命名这条"
        a.informativeText = "在原名前面加前缀、后面加后缀，时间戳主体不动。留空就只加另一边。"
        a.addButton(withTitle: "重命名")
        a.addButton(withTitle: "取消")

        let box = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 52))
        let prefix = NSTextField(frame: NSRect(x: 0, y: 28, width: 320, height: 22))
        prefix.placeholderString = "前缀，比如 PRJ-"
        let suffix = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 22))
        suffix.placeholderString = "后缀，比如 -已确认"
        box.addSubview(prefix)
        box.addSubview(suffix)
        a.accessoryView = box
        a.window.makeFirstResponder(prefix)
        guard a.runModal() == .alertFirstButtonReturn else { return }

        let pre = prefix.stringValue, suf = suffix.stringValue
        guard !(pre.isEmpty && suf.isEmpty) else { return }
        var n = 0
        for url in files {
            let base = url.deletingPathExtension().lastPathComponent
            if History.rename(url, toBase: pre + base + suf) != nil { n += 1 }
        }
        Toast.show(n > 1 ? "改了 \(n) 个名字" : "改好了")
        reload()
        onChanged?()
    }

    /// 打标签：已有标签点一下「+」加、「−」删，新标签写在输入框（1.11.33 起不再整批覆盖）
    @objc private func menuTag() {
        let files = selectedFiles()
        guard !files.isEmpty else { return }
        let chips = TagChipsView(files: files, allTags: PinRecords.allTags())
        let a = NSAlert()
        a.messageText = files.count > 1 ? "给这 \(files.count) 条打标签" : "给这条打标签"
        a.informativeText = "已有标签：点一下变＋（加到全部）、再点变−（从全部删掉）；新标签写在下面。不动就不变。"
        a.addButton(withTitle: "保存")
        a.addButton(withTitle: "取消")
        a.accessoryView = chips
        a.window.makeFirstResponder(chips.field)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let n = applyTagOps(files: files, add: chips.addTags, remove: chips.removeTags,
                            typed: chips.typedTags)
        Toast.show(n == 0 ? "标签没变" : "标签已更新")
        reload()
        onChanged?()
    }

    @objc private func menuFilterByTag(_ sender: NSMenuItem) {
        guard let t = sender.representedObject as? String else { return }
        tagFilters.insert(t)
        saveTagFilters()
        reload()
    }

    @objc private func menuStripTag(_ sender: NSMenuItem) {
        guard let t = sender.representedObject as? String else { return }
        let files = selectedFiles()
        guard !files.isEmpty else { return }
        applyTagOps(files: files, add: [], remove: [t], typed: [])
        Toast.show("已摘掉「\(t)」")
        reload()
        onChanged?()
    }

    /// 管理标签：看每个标签几条，能改名（重名就是合并）
    /// 清理规则：三道闸 + 带标签保护，改完先算一份计划给人看，确认才真删
    @objc func menuCleanupPolicy() {
        let a = NSAlert()
        a.messageText = "历史清理规则"
        a.informativeText = "超出就先删最旧的。预览会告诉你这一轮会删几张、占多少。"
        a.addButton(withTitle: "预览并清理")
        a.addButton(withTitle: "只保存规则")
        a.addButton(withTitle: "取消")

        let box = NSView(frame: NSRect(x: 0, y: 0, width: 330, height: 186))
        func row(_ y: CGFloat, _ title: String, _ value: String) -> NSTextField {
            let label = NSTextField(labelWithString: title)
            label.frame = NSRect(x: 0, y: y + 2, width: 150, height: 18)
            label.font = NSFont.systemFont(ofSize: 12)
            box.addSubview(label)
            let f = NSTextField(frame: NSRect(x: 156, y: y, width: 90, height: 22))
            f.stringValue = value
            box.addSubview(f)
            return f
        }
        let countField = row(158, "最多保留（条）", "\(Settings.historyMaxCount)")
        let mbField = row(130, "占用上限（MB，0=不限）", "\(Settings.historyMaxMB)")
        let daysField = row(102, "只留最近（天，0=不限）", "\(Settings.historyKeepDays)")
        let protect = NSButton(checkboxWithTitle: "不自动删带标签的条目", target: nil, action: nil)
        protect.frame = NSRect(x: 0, y: 74, width: 330, height: 18)
        protect.state = Settings.historyProtectTagged ? .on : .off
        box.addSubview(protect)

        let auto = NSButton(checkboxWithTitle: "每隔", target: nil, action: nil)
        auto.frame = NSRect(x: 0, y: 44, width: 56, height: 18)
        auto.state = Settings.historyAutoPrune ? .on : .off
        box.addSubview(auto)
        let hours = NSTextField(frame: NSRect(x: 58, y: 41, width: 48, height: 22))
        hours.stringValue = "\(Settings.historyPruneHours)"
        box.addSubview(hours)
        let hoursTail = NSTextField(labelWithString: "小时自动按上面的规则清一次（0 = 不跑）")
        hoursTail.frame = NSRect(x: 112, y: 43, width: 220, height: 18)
        hoursTail.font = NSFont.systemFont(ofSize: 12)
        box.addSubview(hoursTail)

        let last = NSTextField(labelWithString: AutoPrune.summary)
        last.frame = NSRect(x: 0, y: 14, width: 330, height: 18)
        last.font = NSFont.systemFont(ofSize: 11)
        last.textColor = .secondaryLabelColor
        box.addSubview(last)
        a.accessoryView = box

        let resp = a.runModal()
        guard resp != .alertThirdButtonReturn else { return }
        Settings.historyMaxCount = Int(countField.stringValue) ?? 100
        Settings.historyMaxMB = Int(mbField.stringValue) ?? 300
        Settings.historyKeepDays = Int(daysField.stringValue) ?? 0
        Settings.historyProtectTagged = protect.state == .on
        Settings.historyAutoPrune = auto.state == .on
        Settings.historyPruneHours = max(0, Int(hours.stringValue) ?? 6)
        Log.write("动作：清理规则 条数=\(Settings.historyMaxCount) 上限=\(Settings.historyMaxMB)MB 天数=\(Settings.historyKeepDays) 保护标签=\(Settings.historyProtectTagged) 自动=\(Settings.historyAutoPrune)/\(Settings.historyPruneHours)h")

        guard resp == .alertFirstButtonReturn else {
            Toast.show("规则已保存，对之后的截屏生效")
            reload()
            return
        }
        let plan = History.prunePlan()
        if plan.urls.isEmpty {
            Toast.show("按这套规则，暂时没有要删的")
            reload()
            return
        }
        let mb = Double(plan.bytes) / 1024 / 1024
        let confirm = NSAlert()
        confirm.messageText = "这一轮会删 \(plan.urls.count) 张"
        confirm.informativeText = String(format: "共 %.1f MB，删掉后不可恢复（原图备份一起清）。要现在执行吗？", mb)
        confirm.addButton(withTitle: "删除")
        confirm.addButton(withTitle: "算了")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        let n = History.prune()
        Toast.show("删了 \(n) 张")
        reload()
        onChanged?()
    }

    @objc func menuManageTags() {
        let counts = PinRecords.tagCounts()
        guard !counts.isEmpty else {
            let a = NSAlert()
            a.messageText = "还没有标签"
            a.informativeText = "在历史面板里右键一条截屏，选「标签 → 打标签…」先建几个。"
            a.addButton(withTitle: "好")
            a.runModal()
            return
        }
        let a = NSAlert()
        a.messageText = "管理标签（共 \(counts.count) 个）"
        a.informativeText = "选中一个标签、改名保存即可全局替换；改成已存在的名字就是合并。"
        a.addButton(withTitle: "改名")
        a.addButton(withTitle: "取消")

        let box = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 150))
        let pop = NSPopUpButton(frame: NSRect(x: 0, y: 122, width: 320, height: 24))
        for c in counts {
            let it = NSMenuItem(title: "\(c.tag)   （\(c.count) 条）", action: nil, keyEquivalent: "")
            it.image = TagPalette.dot(TagPalette.key(for: c.tag))
            pop.menu?.addItem(it)
        }
        box.addSubview(pop)
        let field = NSTextField(frame: NSRect(x: 0, y: 90, width: 320, height: 22))
        field.placeholderString = "改成…（留空不改）"
        field.stringValue = counts[0].tag
        box.addSubview(field)
        let colorRow = TagColorRow(tag: counts[0].tag)
        colorRow.frame = NSRect(x: 0, y: 58, width: 320, height: 24)
        box.addSubview(colorRow)
        let hint = NSTextField(labelWithString: "改名改成已存在的名字 = 合并；颜色点一下即改，「自动」按名字哈希固定一个")
        hint.font = NSFont.systemFont(ofSize: 10.5)
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 0, y: 34, width: 320, height: 16)
        box.addSubview(hint)
        let hint2 = NSTextField(labelWithString: "列表里的小色块就是这个颜色，深浅色模式各自一套")
        hint2.font = NSFont.systemFont(ofSize: 10.5)
        hint2.textColor = .tertiaryLabelColor
        hint2.frame = NSRect(x: 0, y: 16, width: 320, height: 16)
        box.addSubview(hint2)
        a.accessoryView = box

        // 换选哪个标签，输入框跟着带出原名
        let target = TagPopWatcher()
        target.counts = counts
        target.field = field
        target.colorRow = colorRow
        pop.target = target
        pop.action = #selector(TagPopWatcher.changed(_:))
        tagWatcher = target

        a.window.makeFirstResponder(field)
        guard a.runModal() == .alertFirstButtonReturn else { tagWatcher = nil; return }
        defer { tagWatcher = nil }
        let idx = pop.indexOfSelectedItem
        guard counts.indices.contains(idx) else { return }
        let old = counts[idx].tag
        let newName = field.stringValue.trimmingCharacters(in: .whitespaces)
        let n = PinRecords.renameTag(old, to: newName)

        // 颜色跟名字走：改了名就把色挪过去（没改就原位更新）
        let effective = newName.isEmpty ? old : newName
        switch colorRow.picked {
        case .none:
            if effective != old, let c = TagPalette.storedKey(for: old) {
                TagPalette.setColor(nil, for: old)
                // 合并到已有标签时，人家自己的颜色优先，别被覆盖
                if TagPalette.storedKey(for: effective) == nil {
                    TagPalette.setColor(c, for: effective)
                }
            }
        case .auto:
            TagPalette.setColor(nil, for: effective)
        case .key(let k):
            TagPalette.setColor(k, for: effective)
        }

        if n > 0 {
            Toast.show(newName == old ? "颜色已更新" : "「\(old)」→「\(newName)」，改了 \(n) 条")
        } else if newName == old {
            Toast.show(colorRow.picked == .none ? "名字没变" : "颜色已更新")
        } else {
            Toast.show("没改成功，看看标签名是否为空")
        }
        if tagFilters.contains(old) {
            tagFilters.remove(old)
            tagFilters.insert(effective)
            saveTagFilters()
        }
        reload()
        onChanged?()
    }

    /// 标签增删：先算每条自己的旧集合，再加 / 再减，互不影响
    @discardableResult
    func applyTagOps(files: [URL], add: Set<String>, remove: Set<String>, typed: [String]) -> Int {
        var n = 0
        let adds = add.union(typed)
        for url in files {
            let name = url.lastPathComponent
            let before = PinRecords.tags(name)
            var set = Set(before)
            set.formUnion(adds)
            set.subtract(remove)
            let after = Array(set)
            if Set(before) != set {
                PinRecords.setTags(name, after)
                n += 1
            }
        }
        return n
    }

    @objc private func menuCopyPath(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url.path, forType: .string)
        Toast.show("路径已拷贝")
    }

    /// 重新压缩：换更小的编码；没变小就什么都不动
    @objc private func menuRecompress(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let a = NSAlert()
        a.messageText = "重新压缩这张？"
        a.informativeText = "会把它重新编码成 \(sender.tag == 1 ? "JPEG" : "HEIC")（质量 80），原来的文件删掉。"
            + "\n文字边缘会有轻微损失，需要原样保留的图别用这个。"
        a.addButton(withTitle: "压缩")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        guard let r = History.recompress(url, toJPEG: sender.tag == 1) else {
            Toast.show("没变小，保持原样")
            return
        }
        Toast.show("省了 \(ByteCountFormatter.string(fromByteCount: r.saved, countStyle: .file))")
        reload()
        onChanged?()
    }

    @objc private func menuReveal(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func menuDelete(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let key = url.lastPathComponent
        guard History.delete(key) else {
            Toast.show("删不掉：文件可能已经不在了")
            return
        }
        Log.write("动作：面板删除历史 \(key)")
        Toast.show("删掉了这一条")
        reload()
        onChanged?()
    }

    @objc private func menuReplace(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        guard History.promoteOriginal(at: url.lastPathComponent) else {
            Toast.show("原图覆盖失败：备份可能已不在")
            return
        }
        for pin in PinWindow.all where pin.historyKey == url.lastPathComponent {
            if let img = NSImage(contentsOf: url) {
                pin.setImage(img, remember: false, reason: "用原图替换")
                pin.hasEdits = false
                pin.saveState()
            }
        }
        reload()
        onChanged?()
        Toast.show("已用原图替换，标注没了")
    }

    /// 「贴回原图」只贴、不改历史：先落一条新历史再贴，和托盘菜单里的行为一致
    @objc private func menuPinOriginal(_ sender: NSMenuItem) {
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
        Log.write("动作：面板贴回原图 \(url.lastPathComponent)")
        reload()
    }
}

/// 从上往下排的滚动容器（AppKit 默认原点在左下，StackView 当 documentView 会倒着长）
final class FlippedCanvas: NSView {
    override var isFlipped: Bool { true }

    /// 从外面拖进图片 → 返回成功张数
    var onDropFiles: (([URL]) -> Int)?
    /// 双击空白处（行自己会吃掉点击，所以只有空白区会走到这儿）
    var onEmptyDoubleClick: (() -> Void)?
    /// 正在滚（滚轮 / 触控板），用来压掉悬停高亮——不然行从指针底下经过会被照出一道蓝，看着像被选中了
    var onScroll: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onScroll?()
        super.scrollWheel(with: event)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func fileURLs(_ sender: NSDraggingInfo) -> [URL] {
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let items = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: opts) ?? []
        return (items as? [URL] ?? []).filter {
            ["png", "jpg", "jpeg", "heic", "tiff", "gif", "webp"].contains($0.pathExtension.lowercased())
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return false }
        return (onDropFiles?(urls) ?? 0) > 0
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onEmptyDoubleClick?() }
        else { super.mouseDown(with: event) }
    }
}

/// 面板里的一行：缩略图 + 尺寸/时间 + 原图/已标注
/// 管理标签弹窗里「换了个标签就把原名带进输入框」的小中转
/// 「管理标签」底部那一行颜色：8 色 + 自动（跟随名字哈希）
final class TagColorRow: NSView {
    enum Pick: Equatable {
        case none
        case auto
        case key(String)
    }

    private var selected: String?      // 当前存下来的色，nil = 自动
    private var buttons: [String: NSButton] = [:]
    private let autoButton = NSButton()
    private(set) var picked: Pick = .none

    init(tag: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        selected = TagPalette.storedKey(for: tag)
        let label = NSTextField(labelWithString: "颜色")
        label.font = NSFont.systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.frame = NSRect(x: 0, y: 4, width: 30, height: 16)
        addSubview(label)

        for (i, key) in TagPalette.keys.enumerated() {
            let b = NSButton()
            b.isBordered = false
            b.bezelStyle = .shadowlessSquare
            b.setButtonType(.momentaryPushIn)
            b.tag = i
            b.frame = NSRect(x: 32 + CGFloat(i) * 30, y: 3, width: 18, height: 18)
            b.target = self
            b.action = #selector(tapColor(_:))
            b.toolTip = TagPalette.name(key)
            addSubview(b)
            buttons[key] = b
        }
        autoButton.title = "自动"
        autoButton.isBordered = false
        autoButton.font = NSFont.systemFont(ofSize: 11)
        autoButton.frame = NSRect(x: 32 + CGFloat(TagPalette.keys.count) * 30, y: 2, width: 40, height: 20)
        autoButton.target = self
        autoButton.action = #selector(tapAuto(_:))
        addSubview(autoButton)
        repaint()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 换选中的标签时把它的色带出来，并清掉「要不要改」的标记
    func load(tag: String) {
        selected = TagPalette.storedKey(for: tag)
        picked = .none
        repaint()
    }

    @objc private func tapColor(_ sender: NSButton) {
        guard TagPalette.keys.indices.contains(sender.tag) else { return }
        let key = TagPalette.keys[sender.tag]
        selected = key
        picked = .key(key)
        repaint()
    }

    @objc private func tapAuto(_ sender: NSButton) {
        selected = nil
        picked = .auto
        repaint()
    }

    private func repaint() {
        for (key, b) in buttons {
            b.image = TagPalette.swatch(key, checked: selected == key)
        }
        autoButton.contentTintColor = selected == nil ? .labelColor : .tertiaryLabelColor
        autoButton.font = NSFont.systemFont(ofSize: 11,
                                            weight: selected == nil ? .semibold : .regular)
    }
}

final class TagPopWatcher: NSObject {
    var counts: [(tag: String, count: Int)] = []
    weak var field: NSTextField?
    weak var colorRow: TagColorRow?

    @objc func changed(_ sender: NSPopUpButton) {
        let i = sender.indexOfSelectedItem
        guard counts.indices.contains(i) else { return }
        field?.stringValue = counts[i].tag
        colorRow?.load(tag: counts[i].tag)
    }
}

/// 标签编辑面板：每个已有标签一个按钮，三态循环「不动 → 加 → 删」
final class TagChipsView: NSView {

    private enum Mode: Int { case idle = 0, add = 1, remove = 2 }

    private let perFile: [Set<String>]
    private let names: [String]
    private var modes: [String: Mode] = [:]
    private var buttons: [String: NSButton] = [:]
    let field = NSTextField()

    var addTags: Set<String> { Set(modes.filter { $0.value == .add }.keys) }
    var removeTags: Set<String> { Set(modes.filter { $0.value == .remove }.keys) }
    var typedTags: [String] {
        field.stringValue.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    init(files: [URL], allTags: [String]) {
        perFile = files.map { Set(PinRecords.tags($0.lastPathComponent)) }
        names = allTags
        super.init(frame: NSRect(x: 0, y: 0, width: 348, height: 34))

        var y: CGFloat = 0
        var col = 0
        for (i, tag) in allTags.prefix(12).enumerated() {
            if col == 0 { y = CGFloat(i / 3) * 26 }
            let b = NSButton(title: "", target: self, action: #selector(tap(_:)))
            b.bezelStyle = .rounded
            b.setButtonType(.momentaryPushIn)
            b.tag = i
            b.frame = NSRect(x: CGFloat(col) * 116, y: y, width: 110, height: 24)
            b.font = NSFont.systemFont(ofSize: 11.5)
            addSubview(b)
            buttons[tag] = b
            col = (col + 1) % 3
            paint(tag)
        }
        let rows = CGFloat((min(allTags.count, 12) + 2) / 3)
        let top = max(0, rows) * 26
        field.frame = NSRect(x: 0, y: top + 4, width: 348, height: 22)
        field.placeholderString = "新标签，逗号分隔（如 项目B, 待跟进）"
        addSubview(field)
        frame = NSRect(x: 0, y: 0, width: 348, height: top + 30)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 三态：全员已有 → 点一次变「删」；部分有 / 都没有 → 点一次变「加」
    @objc private func tap(_ sender: NSButton) {
        guard names.indices.contains(sender.tag) else { return }
        let tag = names[sender.tag]
        let cur = modes[tag] ?? .idle
        let allHave = perFile.allSatisfy { $0.contains(tag) }
        switch cur {
        case .idle: modes[tag] = allHave ? .remove : .add
        case .add: modes[tag] = .idle
        case .remove: modes[tag] = .idle
        }
        paint(tag)
    }

    private func paint(_ tag: String) {
        guard let b = buttons[tag] else { return }
        let mode = modes[tag] ?? .idle
        let allHave = perFile.allSatisfy { $0.contains(tag) }
        let someHave = perFile.contains { $0.contains(tag) }
        switch mode {
        case .add:
            b.title = "＋ " + tag
            b.contentTintColor = .systemGreen
        case .remove:
            b.title = "− " + tag
            b.contentTintColor = .systemRed
        case .idle:
            if allHave { b.title = "✓ " + tag; b.contentTintColor = .labelColor }
            else if someHave { b.title = "± " + tag; b.contentTintColor = .secondaryLabelColor }
            else { b.title = tag; b.contentTintColor = .tertiaryLabelColor }
        }
    }
}

final class HistoryRowView: NSView, NSDraggingSource {

    private let thumb: NSImage?
    private let ratio: CGFloat?
    private let title: String
    private let subtitle: String
    private let edited: Bool
    private var hovered = false
    /// 滚动期间不做悬停高亮（全局开关，滚动结束由面板恢复）
    static var hoverAllowed = true
    /// 行尾的标签小色块
    private let tags: [String]
    private var tracking: NSTrackingArea?
    var isSelected = false { didSet { needsDisplay = true } }
    /// 点一下：参数是「按住 shift」（连选）与「按住 ⌘/Ctrl」（切换这一行）
    var onClick: ((Bool, Bool) -> Void)?
    var onRightClick: ((NSPoint) -> Void)?
    /// 拖这一行时要带出去的文件（选中多条时就是整批）
    var dragURLs: (() -> [URL])?
    private var downAt: NSPoint = .zero
    private var draggingSession: NSDraggingSession?

    init(thumb: NSImage?, ratio: CGFloat?, title: String, subtitle: String, edited: Bool,
         tags: [String] = []) {
        self.thumb = thumb
        self.ratio = ratio
        self.title = title
        self.subtitle = subtitle
        self.edited = edited
        self.tags = tags
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 64))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// 自检用：读到 dragURLs 实际返回的那批文件
    func dragURLsForTesting() -> [URL] { dragURLs?() ?? [] }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero,
                               options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    /// 悬停进出（面板拿去延时弹预览）
    var onHover: ((Bool) -> Void)?

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
        onHover?(false)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event.locationInWindow)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onRightClick?(event.locationInWindow)
            return
        }
        downAt = event.locationInWindow
        pendingClick = (event.modifierFlags.contains(.shift), event.modifierFlags.contains(.command))
    }

    private var pendingClick: (Bool, Bool)?

    /// 抬手时位移还在 4pt 内才算「点了一下」：滚动、拖出去都不会顺带改选中
    override func mouseUp(with event: NSEvent) {
        defer { pendingClick = nil }
        guard draggingSession == nil, let pending = pendingClick else { return }
        let dx = event.locationInWindow.x - downAt.x
        let dy = event.locationInWindow.y - downAt.y
        guard dx * dx + dy * dy <= 16 else { return }
        onClick?(pending.0, pending.1)
    }

    /// 拖出阈值 4pt 才开始拖，免得手抖把「点一下」变成「拖出去」
    override func mouseDragged(with event: NSEvent) {
        guard draggingSession == nil else { return }
        let dx = event.locationInWindow.x - downAt.x
        let dy = event.locationInWindow.y - downAt.y
        guard dx * dx + dy * dy > 16 else { return }
        let urls = dragURLs?() ?? []
        guard !urls.isEmpty else { return }

        let items: [NSDraggingItem] = urls.enumerated().map { i, url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let icon = NSImage(contentsOf: url) ?? NSImage(size: NSSize(width: 64, height: 44))
            let size = icon.size.width > 0 ? icon.size : NSSize(width: 64, height: 44)
            let k = min(1.0, 120.0 / max(size.width, size.height))
            let w = size.width * k, h = size.height * k
            // 多张时叠着微微错开，看起来是一摞
            let origin = NSPoint(x: 12 + CGFloat(i) * 6, y: 10 - CGFloat(i) * 4)
            item.setDraggingFrame(NSRect(x: origin.x, y: origin.y, width: w, height: h),
                                  contents: icon)
            return item
        }
        let session = beginDraggingSession(with: items, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        draggingSession = session
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        draggingSession = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelected {
            NSColor.controlAccentColor.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6).fill()
        } else if hovered && HistoryRowView.hoverAllowed {
            NSColor.labelColor.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6).fill()
        }
        let box = NSRect(x: 12, y: 10, width: 76, height: 44)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
        NSColor.black.withAlphaComponent(0.14).setStroke()
        let border = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
        border.lineWidth = 1
        border.stroke()
        if let thumb {
            var w = box.width - 6
            var h = w / max(0.2, ratio ?? 1)
            if h > box.height - 6 {
                h = box.height - 6
                w = h * max(0.2, ratio ?? 1)
            }
            let r = NSRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
            thumb.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
        }

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        (title as NSString).draw(at: NSPoint(x: box.maxX + 12, y: 14), withAttributes: titleAttrs)
        let sub = (edited ? "✎ " : "") + subtitle
        (sub as NSString).draw(at: NSPoint(x: box.maxX + 12, y: 36), withAttributes: subAttrs)

        if !tags.isEmpty {
            var x = bounds.maxX - 12
            let shown = Array(tags.prefix(2))
            var labels = shown
            if tags.count > 2 { labels.append("+\(tags.count - 2)") }
            for text in labels.reversed() {
                // 标签用自己那一色；「+N」这种计数保持中性灰
                let isTag = shown.contains(text)
                let tint = isTag ? TagPalette.color(for: text) : NSColor.secondaryLabelColor
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                    .foregroundColor: tint
                ]
                let w = (text as NSString).size(withAttributes: attrs).width + 12
                let chip = NSRect(x: x - w, y: 34, width: w, height: 16)
                if chip.minX < box.maxX + 60 { break }
                tint.withAlphaComponent(TagPalette.chipFillAlpha).setFill()
                NSBezierPath(roundedRect: chip, xRadius: 8, yRadius: 8).fill()
                (text as NSString).draw(at: NSPoint(x: chip.minX + 6, y: chip.minY + 3), withAttributes: attrs)
                x = chip.minX - 5
            }
        }
    }
}

/// 按日期分节的小标题：「今天 · 12-18 周四」+「12 张 · 8.3 MB」
final class DayHeaderView: NSView {
    let titleText: String
    private let detailText: String

    init(title: String, detail: String) {
        titleText = title
        detailText = detail
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let dAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5),
            .foregroundColor: NSColor.tertiaryLabelColor
        ]
        let t = titleText as NSString
        let d = detailText as NSString
        let th = t.size(withAttributes: attrs)
        t.draw(at: NSPoint(x: 2, y: (bounds.height - th.height) / 2), withAttributes: attrs)
        let dh = d.size(withAttributes: dAttrs)
        d.draw(at: NSPoint(x: bounds.width - dh.width - 2, y: (bounds.height - dh.height) / 2),
               withAttributes: dAttrs)
        // 底部一条极淡的分隔线
        NSColor.separatorColor.withAlphaComponent(0.25).setFill()
        NSRect(x: 2, y: bounds.height - 1, width: bounds.width - 4, height: 1).fill()
    }
}

/// 右侧的「一天一个点」时间轴：点一下跳到那天
final class DayRailView: NSView {
    var days: [String] = []
    var contentHeight: CGFloat = 0
    var viewportHeight: CGFloat = 0
    var onPick: ((Int) -> Void)?

    private var dotY: [CGFloat] = []
    private var hovered = -1

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard !days.isEmpty else { dotY = []; return }
        let usable = max(1, bounds.height - 8)
        var ys: [CGFloat] = []
        for i in days.indices {
            let p = days.count == 1 ? 0 : CGFloat(i) / CGFloat(days.count - 1)
            ys.append(4 + usable * p)
        }
        dotY = ys

        let line = NSBezierPath()
        line.move(to: NSPoint(x: bounds.midX, y: 4))
        line.line(to: NSPoint(x: bounds.midX, y: bounds.height - 4))
        NSColor.separatorColor.withAlphaComponent(0.45).setStroke()
        line.lineWidth = 1
        line.stroke()

        for (i, y) in ys.enumerated() {
            let r: CGFloat = (i == hovered) ? 3.6 : 2.2
            let dot = NSBezierPath(ovalIn: NSRect(x: bounds.midX - r, y: y - r, width: r * 2, height: r * 2))
            (i == hovered ? NSColor.controlAccentColor : NSColor.secondaryLabelColor).setFill()
            dot.fill()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let i = nearestIndex(p.y)
        if i != hovered { hovered = i; needsDisplay = true }
        toolTip = (i >= 0 && days.indices.contains(i)) ? days[i] : nil
    }

    override func mouseExited(with event: NSEvent) {
        if hovered != -1 { hovered = -1; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let i = nearestIndex(p.y)
        if i >= 0 { onPick?(i) }
    }

    private func nearestIndex(_ y: CGFloat) -> Int {
        guard !dotY.isEmpty else { return -1 }
        var best = -1
        var bestD: CGFloat = 14
        for (i, dy) in dotY.enumerated() {
            let d = abs(dy - y)
            if d < bestD { bestD = d; best = i }
        }
        return best
    }
}


extension HistoryPanelController: NSSearchFieldDelegate {
    /// Esc 一键清空搜索；回车立刻把这一串记进最近搜索
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === search else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            guard !search.stringValue.isEmpty else { return false }   // 本来就空 → 让 Esc 去干别的（比如关窗口）
            search.stringValue = ""
            searchChanged()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            Settings.noteSearch(search.stringValue)
            search.recentSearches = Settings.recentSearches
            noteRecentTimer?.invalidate()
            return true
        }
        return false
    }
}
