// 枚举窗口（辅助功能 API + CGWindowList），以及聚焦 / 关闭 / 最小化等操作
import AppKit
import ApplicationServices

struct SwitchItem: Identifiable {
    enum State { case normal, minimized, hidden, otherSpace, windowless }

    let id: String
    let pid: pid_t
    let app: NSRunningApplication
    let appName: String
    let bundleID: String?
    let icon: NSImage
    let title: String
    let windowID: CGWindowID?
    let ax: AXUIElement?
    let state: State
    let windowCount: Int        // 按应用模式下该应用的窗口数
    let frame: CGRect?          // 屏幕坐标（左上原点）

    var badge: String? {
        switch state {
        case .normal: return nil
        case .minimized: return "已最小化"
        case .hidden: return "已隐藏"
        case .otherSpace: return "其他桌面"
        case .windowless: return "无窗口"
        }
    }
}

enum Windows {
    private static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    private static func axFrame(_ el: AXUIElement) -> CGRect? {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sv) == .success,
              let p = pv, let s = sv else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    private struct AXWin {
        let el: AXUIElement
        let wid: CGWindowID?
        let title: String
        let minimized: Bool
        let frame: CGRect?
    }

    private static func axWindows(pid: pid_t) -> [AXWin] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)   // 卡死的应用不拖慢切换器
        guard let wins: [AXUIElement] = attr(app, kAXWindowsAttribute) else { return [] }
        return wins.compactMap { w in
            let subrole: String? = attr(w, kAXSubroleAttribute)
            guard subrole == kAXStandardWindowSubrole || subrole == kAXDialogSubrole else { return nil }
            let frame = axFrame(w)
            if let f = frame, f.width < 60 || f.height < 40 { return nil }
            return AXWin(el: w, wid: Private.windowID(of: w),
                         title: attr(w, kAXTitleAttribute) ?? "",
                         minimized: attr(w, kAXMinimizedAttribute) ?? false,
                         frame: frame)
        }
    }

    /// 生成切换列表。较慢（每个应用一次跨进程调用），请在后台队列调用
    static func snapshot(prefs: PrefsSnapshot) -> [SwitchItem] {
        let activity = Activity.shared
        let apps = Activity.userApps().filter { !prefs.excluded.contains($0.bundleIdentifier ?? "") }

        // 当前桌面上从前到后的窗口顺序
        var zOrder: [CGWindowID: Int] = [:]
        var pidsWithAnyWindow = Set<pid_t>()
        // 其他桌面上的窗口：辅助功能 API 只能看到当前桌面，这里用 WindowServer 的列表补上
        var cgWindows: [pid_t: [(id: CGWindowID, title: String, size: CGSize)]] = [:]
        let currentSpaces = Private.currentSpaceIDs()
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for (i, w) in list.enumerated() where (w[kCGWindowLayer as String] as? Int) == 0 {
                if let id = w[kCGWindowNumber as String] as? CGWindowID { zOrder[id] = i }
            }
        }
        if let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in all where (w[kCGWindowLayer as String] as? Int) == 0 {
                guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                      let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                      (b["Width"] ?? 0) >= 100, (b["Height"] ?? 0) >= 60,
                      let wid = w[kCGWindowNumber as String] as? CGWindowID,
                      zOrder[wid] != nil || Private.isOnOtherSpace(wid, current: currentSpaces) else { continue }
                pidsWithAnyWindow.insert(pid)
                let alpha = w[kCGWindowAlpha as String] as? Double ?? 1
                if let id = w[kCGWindowNumber as String] as? CGWindowID, zOrder[id] == nil, alpha > 0,
                   (b["Width"] ?? 0) >= 200, (b["Height"] ?? 0) >= 120,
                   let title = w[kCGWindowName as String] as? String, !title.isEmpty, !looksInternal(title) {
                    cgWindows[pid, default: []].append((id, title, CGSize(width: b["Width"] ?? 0, height: b["Height"] ?? 0)))
                }
            }
        }

        // 并发读取每个应用的窗口
        var perApp = [[AXWin]](repeating: [], count: apps.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            let r = axWindows(pid: apps[i].processIdentifier)
            lock.lock(); perApp[i] = r; lock.unlock()
        }

        let screenRect: CGRect? = prefs.onlyCurrentScreen ? prefs.mouseScreenFrameTopLeft : nil
        var items: [(SwitchItem, (Int, Int, Int))] = []

        for (i, app) in apps.enumerated() {
            let pid = app.processIdentifier
            let name = app.localizedName ?? "?"
            let icon = app.icon ?? NSImage(size: .zero)
            let rank = activity.rank(pid)
            var wins = perApp[i]
            if let r = screenRect {
                wins = wins.filter { w in w.frame.map { r.intersects($0) } ?? true }
            }

            if prefs.mode == .apps {
                let visible = wins.filter { !$0.minimized }
                let front = visible.min { (zOrder[$0.wid ?? 0] ?? .max) < (zOrder[$1.wid ?? 0] ?? .max) } ?? wins.first
                let state: SwitchItem.State =
                    app.isHidden ? .hidden :
                    wins.isEmpty ? (pidsWithAnyWindow.contains(pid) ? .otherSpace : .windowless) :
                    visible.isEmpty ? .minimized : .normal
                if state == .windowless && !prefs.showWindowless { continue }
                if screenRect != nil && wins.isEmpty { continue }
                let item = SwitchItem(id: "a\(pid)", pid: pid, app: app, appName: name, bundleID: app.bundleIdentifier,
                                      icon: icon, title: name, windowID: front?.wid, ax: front?.el,
                                      state: state, windowCount: wins.count, frame: front?.frame)
                items.append((item, (0, rank, 0)))
                continue
            }

            // 其他桌面的窗口（需要“屏幕录制”权限才能拿到标题，没有权限时退回为应用卡片）
            let known = Set(perApp[i].compactMap(\.wid))
            let others = screenRect == nil ? (cgWindows[pid] ?? []).filter { !known.contains($0.id) } : []
            for (j, o) in others.enumerated() {
                let item = SwitchItem(id: "w\(o.id)-\(pid)", pid: pid, app: app, appName: name,
                                      bundleID: app.bundleIdentifier, icon: icon, title: o.title,
                                      windowID: o.id, ax: nil, state: app.isHidden ? .hidden : .otherSpace,
                                      windowCount: wins.count + others.count, frame: CGRect(origin: .zero, size: o.size))
                items.append((item, (1, rank, 1000 + j)))
            }

            if wins.isEmpty {
                if screenRect != nil || !others.isEmpty { continue }
                let state: SwitchItem.State = app.isHidden ? .hidden : (pidsWithAnyWindow.contains(pid) ? .otherSpace : .windowless)
                if state == .windowless && !prefs.showWindowless { continue }
                let item = SwitchItem(id: "a\(pid)", pid: pid, app: app, appName: name, bundleID: app.bundleIdentifier,
                                      icon: icon, title: name, windowID: nil, ax: nil,
                                      state: state, windowCount: 0, frame: nil)
                items.append((item, (2, rank, 0)))
                continue
            }

            for (j, w) in wins.enumerated() {
                let state: SwitchItem.State = app.isHidden ? .hidden : (w.minimized ? .minimized : .normal)
                if (state == .minimized || state == .hidden) && !prefs.showMinimized { continue }
                let z = w.wid.flatMap { zOrder[$0] }
                let item = SwitchItem(id: "w\(w.wid ?? 0)-\(pid)-\(j)", pid: pid, app: app, appName: name,
                                      bundleID: app.bundleIdentifier, icon: icon,
                                      title: w.title.isEmpty ? name : w.title,
                                      windowID: w.wid, ax: w.el, state: state, windowCount: wins.count, frame: w.frame)
                // 当前桌面可见窗口按前后顺序；其余（最小化 / 隐藏 / 其他桌面）按应用的最近使用顺序
                items.append((item, z.map { (0, $0, 0) } ?? (1, rank, j)))
            }
        }

        return items.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// 像 “MainMenuPanelView” 这种类名式标题，是应用内部的隐藏窗口，不是给用户看的
    private static func looksInternal(_ t: String) -> Bool {
        t.range(of: #"^[A-Z][A-Za-z0-9]*(View|Window|Panel|Controller|Host|Overlay)$"#, options: .regularExpression) != nil
    }

    // MARK: 操作

    static func focus(_ item: SwitchItem) {
        let app = item.app
        if app.isHidden { app.unhide() }
        if item.windowID == nil && item.ax == nil {
            // 没有窗口：效果等同点击 Dock 图标，多数应用会新开一个窗口
            if let url = app.bundleURL {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
            }
            if !Private.bringToFront(pid: item.pid, windowID: nil) { app.activate() }
            return
        }
        if let ax = item.ax {
            if item.state == .minimized {
                AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
        }
        if !Private.bringToFront(pid: item.pid, windowID: item.windowID) {
            app.activate()
        }
        if item.ax == nil, let wid = item.windowID {
            // 桌面切换动画结束后，窗口才出现在辅助功能 API 里
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                if let w = axWindows(pid: item.pid).first(where: { $0.wid == wid }) {
                    AXUIElementPerformAction(w.el, kAXRaiseAction as CFString)
                    AXUIElementSetAttributeValue(w.el, kAXMainAttribute as CFString, kCFBooleanTrue)
                }
            }
        }
        if let ax = item.ax {
            AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(ax, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
    }

    /// 返回 false 表示无法关闭（例如其他桌面的窗口）
    @discardableResult
    static func close(_ item: SwitchItem) -> Bool {
        guard let ax = item.ax, let btn: AXUIElement = attr(ax, kAXCloseButtonAttribute) else { return false }
        return AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success
    }

    static func minimize(_ item: SwitchItem) {
        guard let ax = item.ax else { return }
        let now: Bool = attr(ax, kAXMinimizedAttribute) ?? false
        AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, now ? kCFBooleanFalse : kCFBooleanTrue)
    }

    static func toggleHide(_ item: SwitchItem) {
        if item.app.isHidden { item.app.unhide() } else { item.app.hide() }
    }

    static func toggleFullscreen(_ item: SwitchItem) {
        guard let ax = item.ax else { return }
        let fs: Bool = attr(ax, "AXFullScreen") ?? false
        AXUIElementSetAttributeValue(ax, "AXFullScreen" as CFString, fs ? kCFBooleanFalse : kCFBooleanTrue)
    }

    /// 窗口数；读取失败（应用无响应等）返回 nil，和“确实没有窗口”区分开
    static func reliableWindowCount(pid: pid_t) -> Int? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v)
        if err == .noValue { return 0 }
        guard err == .success, let wins = v as? [AXUIElement] else { return nil }
        return wins.filter { w in
            var sr: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &sr)
            let s = sr as? String
            return s == kAXStandardWindowSubrole || s == kAXDialogSubrole
        }.count
    }

    /// 每个应用的窗口数（后台管理面板用）
    static func windowCounts(pids: [pid_t]) -> [pid_t: Int] {
        var r = [pid_t: Int]()
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: pids.count) { i in
            let c = axWindows(pid: pids[i]).count
            lock.lock(); r[pids[i]] = c; lock.unlock()
        }
        return r
    }

    /// 在任意桌面上有“有标题的正常窗口”的进程（辅助功能 API 看不到其他桌面）
    static func pidsWithTitledWindows() -> Set<pid_t> {
        var r = Set<pid_t>()
        let current = Private.currentSpaceIDs()
        guard let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return r }
        for w in all where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (b["Width"] ?? 0) >= 200, (b["Height"] ?? 0) >= 120,
                  let t = w[kCGWindowName as String] as? String, !t.isEmpty, !looksInternal(t),
                  let wid = w[kCGWindowNumber as String] as? CGWindowID,
                  (w[kCGWindowIsOnscreen as String] as? Bool) == true || Private.isOnOtherSpace(wid, current: current) else { continue }
            r.insert(pid)
        }
        return r
    }

    /// 应用最前面那个窗口的 ID（后台管理面板的缩略图）
    static func frontWindowIDs() -> [pid_t: CGWindowID] {
        var r = [pid_t: CGWindowID]()
        guard let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return r }
        for w in all where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, r[pid] == nil,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (b["Width"] ?? 0) >= 200, (b["Height"] ?? 0) >= 120 else { continue }
            r[pid] = id
        }
        return r
    }
}

/// 后台线程读取设置用的快照（Prefs 只在主线程访问）
struct PrefsSnapshot {
    let mode: SwitchMode
    let excluded: Set<String>
    let showWindowless: Bool
    let showMinimized: Bool
    let onlyCurrentScreen: Bool
    let mouseScreenFrameTopLeft: CGRect?

    @MainActor static func current() -> PrefsSnapshot {
        let p = Prefs.shared
        var screen: CGRect?
        let mouse = NSEvent.mouseLocation
        if let s = NSScreen.screens.first(where: { $0.frame.contains(mouse) }), let primary = NSScreen.screens.first {
            // 转成 AX 使用的左上原点坐标
            let f = s.frame
            screen = CGRect(x: f.minX, y: primary.frame.maxY - f.maxY, width: f.width, height: f.height)
        }
        return PrefsSnapshot(mode: p.mode, excluded: Set(p.excluded), showWindowless: p.showWindowless,
                             showMinimized: p.showMinimized, onlyCurrentScreen: p.onlyCurrentScreen,
                             mouseScreenFrameTopLeft: screen)
    }
}
