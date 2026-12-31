import AppKit



final class AppUpdater {

    // ============ 本站配置（每个应用只改这四行）============
    static let repo = "MufuDe/SnipSpot"
    static let displayName = "SnipSpot"          // 提示框里显示的名字
    static let appBundleName = "SnipSpot"        // /Applications 下的 .app 名（不含扩展名）
    static let cliName: String? = nil                // 有命令行的填名字，如 "malu"；没有填 nil
    // =====================================================

    static let shared = AppUpdater()

    private let lastCheckKey = "appUpdaterLastCheck"
    private let dayInterval: TimeInterval = 24 * 60 * 60
    private var isChecking = false
    private var isInstalling = false

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
    }

    private struct Release {
        let version: String
        let tag: String
        let pageURL: String
        let assetURL: String?
    }

    // MARK: - 入口

    /// 启动后调用：一天最多静默查一次，失败不打扰。
    func autoCheckIfDue() {
        guard autoUpdateEnabled else { return }
        if let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < autoUpdateInterval.seconds { return }
        check(silent: true)
    }


    /// 菜单里点「检查更新…」
    func checkManual() { check(silent: false) }

    // MARK: - 自动更新偏好

    /// 自动检查的开关与频率。键名统一 update.*；各应用 UserDefaults 相互独立，同名键不冲突。
    enum AutoInterval: String, CaseIterable {
        case daily, weekly, monthly

        var title: String {
            switch self {
            case .daily: return "每天"
            case .weekly: return "每周"
            case .monthly: return "每月"
            }
        }

        var seconds: TimeInterval {
            switch self {
            case .daily: return 24 * 60 * 60
            case .weekly: return 7 * 24 * 60 * 60
            case .monthly: return 30 * 24 * 60 * 60
            }
        }
    }

    var autoUpdateEnabled: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: "update.autoEnabled") == nil { return true }
            return d.bool(forKey: "update.autoEnabled")
        }
        set { UserDefaults.standard.set(newValue, forKey: "update.autoEnabled") }
    }

    var autoUpdateInterval: AutoInterval {
        get {
            let raw = UserDefaults.standard.string(forKey: "update.autoInterval") ?? ""
            return AutoInterval(rawValue: raw) ?? .weekly
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "update.autoInterval") }
    }

    /// 点「更新设置…」：自动检查开关 + 频率（每天／每周／每月，默认每周）。
    func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "更新设置"
        alert.informativeText = "关掉自动检查后，只在你想更新时点「检查更新…」。"
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "取消")

        let check = NSButton(checkboxWithTitle: "自动检查更新", target: nil, action: nil)
        check.state = autoUpdateEnabled ? .on : .off
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 110, height: 26), pullsDown: false)
        popup.addItems(withTitles: AutoInterval.allCases.map(\.title))
        popup.selectItem(at: AutoInterval.allCases.firstIndex(of: autoUpdateInterval) ?? 1)
        let label = NSTextField(labelWithString: "检查频率：")
        let row = NSStackView(views: [label, popup])
        row.orientation = .horizontal
        row.spacing = 8
        let box = NSStackView(views: [check, row])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 10
        box.frame = NSRect(x: 0, y: 0, width: 240, height: 58)
        alert.accessoryView = box

        if alert.runModal() == .alertFirstButtonReturn {
            autoUpdateEnabled = check.state == .on
            let idx = max(0, min(popup.indexOfSelectedItem, AutoInterval.allCases.count - 1))
            autoUpdateInterval = AutoInterval.allCases[idx]
            if autoUpdateEnabled { autoCheckIfDue() }
        }
    }

    // MARK: - 检查

    private func check(silent: Bool) {
        guard !isChecking else { return }
        isChecking = true
        guard let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases?per_page=10") else {
            isChecking = false; return
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self else { return }
            DispatchQueue.main.async {
                self.isChecking = false
                UserDefaults.standard.set(Date(), forKey: self.lastCheckKey)

                if let error {
                    if !silent {
                        self.alert("检查更新没成功",
                                   "连不上 api.github.com：\(error.localizedDescription)\n\n网络恢复后再试一次。")
                    }
                    return
                }
                guard let data else {
                    if !silent { self.alert("检查更新没成功", "没拿到返回内容，稍后再试。") }
                    return
                }
                guard let release = self.bestRelease(from: data) else {
                    if !silent {
                        self.alert("还没有发布过版本",
                                   "GitHub 上这个仓还没有 Release：\ngithub.com/\(Self.repo)/releases\n\n先用源码安装，或发一次版本后就会出现在这里。")
                    }
                    return
                }
                if Self.isNewer(release.version, than: self.currentVersion) {
                    self.presentUpdate(release)
                } else if !silent {
                    self.alert("已是最新版本",
                               "当前 \(self.currentVersion)，GitHub 上最新 \(release.version)。")
                }
            }
        }.resume()
    }

    private func bestRelease(from data: Data) -> Release? {
        guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        var best: Release?
        for item in list {
            if let draft = item["draft"] as? Bool, draft { continue }
            if item["prerelease"] as? Bool ?? false { continue }
            guard let tag = item["tag_name"] as? String else { continue }
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard version.first?.isNumber == true else { continue }

            var zip: String?
            var dmg: String?
            for asset in item["assets"] as? [[String: Any]] ?? [] {
                guard let name = (asset["name"] as? String)?.lowercased(),
                      let u = asset["browser_download_url"] as? String else { continue }
                if name.hasSuffix(".zip") { zip = zip ?? u }
                if name.hasSuffix(".dmg") { dmg = dmg ?? u }
            }
            let r = Release(version: version,
                            tag: tag,
                            pageURL: item["html_url"] as? String ?? "https://github.com/\(Self.repo)/releases",
                            assetURL: zip ?? dmg)
            if best == nil || Self.isNewer(version, than: best!.version) { best = r }
        }
        return best
    }

    /// 按段比数字：1.3.0 > 1.2.10
    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - 提示

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "好")
        a.runModal()
    }

    private func presentUpdate(_ release: Release) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "\(Self.displayName) 有新版本 \(release.version)"
        a.informativeText = "当前 \(currentVersion)，最新 \(release.version)。\n\n"
            + "安装会弹一次管理员密码，用来替换 /Applications/\(Self.appBundleName).app"
            + (Self.cliName != nil ? " 并同步命令行工具。" : "。")
        a.addButton(withTitle: release.assetURL != nil ? "下载并安装" : "打开下载页")
        a.addButton(withTitle: "稍后")
        if a.runModal() == .alertFirstButtonReturn {
            if let asset = release.assetURL, let url = URL(string: asset) {
                install(from: url, version: release.version)
            } else if let page = URL(string: release.pageURL) {
                NSWorkspace.shared.open(page)
            }
        }
    }

    // MARK: - 下载与安装

    private func install(from url: URL, version: String) {
        guard !isInstalling else { return }
        isInstalling = true
        let panel = AppUpdaterPanel(title: "\(Self.displayName) 更新")

        let task = URLSession.shared.downloadTask(with: url) { [weak self] tmp, _, error in
            guard let self else { return }
            DispatchQueue.main.async {
                if let error {
                    panel.close(); self.isInstalling = false
                    self.alert("下载失败", "\(error.localizedDescription)\n\n可以去 github.com/\(Self.repo)/releases 手动下载。")
                    return
                }
                guard let tmp else {
                    panel.close(); self.isInstalling = false
                    self.alert("下载失败", "文件为空，稍后再试。")
                    return
                }
                let ext = url.pathExtension.isEmpty ? "zip" : url.pathExtension
                let staged = FileManager.default.temporaryDirectory
                    .appendingPathComponent("appupdate-\(UUID().uuidString).\(ext)")
                try? FileManager.default.removeItem(at: staged)
                try? FileManager.default.copyItem(at: tmp, to: staged)

                panel.update("正在安装…")
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome = Self.replace(from: staged)
                    try? FileManager.default.removeItem(at: staged)
                    DispatchQueue.main.async {
                        panel.close(); self.isInstalling = false
                        switch outcome {
                        case .success:
                            let done = NSAlert()
                            done.messageText = "已安装 \(version)"
                            done.informativeText = "\(Self.displayName) 会重启一次生效。"
                            done.addButton(withTitle: "立即重启")
                            done.addButton(withTitle: "稍后")
                            if done.runModal() == .alertFirstButtonReturn { Self.relaunch() }
                        case .failure(let message):
                            self.alert("安装失败", message + "\n\n也可以手动下载后拖进「应用程序」。")
                        }
                    }
                }
            }
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            panel.setProgress(task.progress.fractionCompleted)
        }
        task.resume()
        panel.onClose = { timer.invalidate() }
    }

    private enum InstallResult { case success; case failure(String) }

    private static func replace(from file: URL) -> InstallResult {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("appupdate-\(UUID().uuidString)")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        var appPath: String?
        var cliPath: String?
        let ext = file.pathExtension.lowercased()

        if ext == "zip" {
            guard shell("/usr/bin/ditto", ["-x", "-k", file.path, work.path]) == 0 else {
                return .failure("解压更新包失败")
            }
            appPath = firstApp(in: work)?.path
            if let cli = cliName {
                let p = work.appendingPathComponent(cli).path
                if fm.fileExists(atPath: p) { cliPath = p }
            }
        } else if ext == "dmg" {
            let mount = work.appendingPathComponent("mnt")
            try? fm.createDirectory(at: mount, withIntermediateDirectories: true)
            guard shell("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noverify",
                                             "-mountpoint", mount.path, file.path]) == 0 else {
                return .failure("挂载 dmg 失败")
            }
            defer { _ = shell("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
            appPath = firstApp(in: mount)?.path
        } else {
            return .failure("不认识的更新包格式（\(ext)）")
        }

        guard let newApp = appPath else { return .failure("更新包里没找到 .app") }

        let dest = "/Applications/\(appBundleName).app"
        var script = "/bin/rm -rf '\(dest)'; /usr/bin/ditto '\(newApp)' '\(dest)'; /usr/bin/xattr -cr '\(dest)'"
        if let cli = cliPath, let cliName {
            script += "; /bin/mkdir -p /usr/local/bin; /bin/cp '\(cli)' '/usr/local/bin/\(cliName)'; /bin/chmod 755 '/usr/local/bin/\(cliName)'"
        }
        let (ok, output) = runAsAdmin(script)
        guard ok else {
            let tail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(tail.isEmpty ? "替换 \(dest) 失败（授权被取消？）" : tail)
        }
        return .success
    }

    private static func firstApp(in dir: URL) -> URL? {
        guard let en = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return nil }
        for case let item as URL in en where item.pathExtension == "app" { return item }
        return nil
    }

    private static func shell(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func runAsAdmin(_ script: String) -> (Bool, String) {
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (false, error.localizedDescription) }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (p.terminationStatus == 0, out)
    }

    static func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }
}

/// 下载时的小浮窗（与码路一致的外观）
final class AppUpdaterPanel {

    private let window: NSWindow
    private let label: NSTextField
    private let bar: NSProgressIndicator
    var onClose: (() -> Void)?

    init(title: String) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 96),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.center()

        let spinner = NSProgressIndicator(frame: NSRect(x: 24, y: 44, width: 18, height: 18))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        w.contentView?.addSubview(spinner)

        bar = NSProgressIndicator(frame: NSRect(x: 50, y: 20, width: 226, height: 8))
        bar.style = .bar
        bar.isIndeterminate = true
        bar.controlSize = .small
        bar.startAnimation(nil)
        w.contentView?.addSubview(bar)

        label = NSTextField(labelWithString: "正在下载…")
        label.frame = NSRect(x: 50, y: 42, width: 226, height: 20)
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingMiddle
        w.contentView?.addSubview(label)

        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func update(_ text: String) { label.stringValue = text }

    func setProgress(_ fraction: Double) {
        guard fraction > 0 else { return }
        bar.isIndeterminate = false
        bar.doubleValue = fraction * 100
        label.stringValue = String(format: "正在下载… %d%%", Int(fraction * 100))
    }

    func close() {
        onClose?()
        window.close()
    }
}
