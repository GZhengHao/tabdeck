// 应用规则：关掉最后一个窗口就退出；受保护的应用要连按两次 ⌘Q；内存压力提醒
import AppKit
import SwiftUI
import UserNotifications

@MainActor
final class AppRules {
    private var timer: Timer?
    private var lastCounts: [pid_t: Int] = [:]
    private var zeroStreak: [pid_t: Int] = [:]
    private var lastQ: (pid: pid_t, t: Date)?
    private var pressureStreak = 0
    private var lastPressureAlert: Date?
    private let sampler = ProcSampler()
    private let hud = HUD()

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private var ticks = 0

    private func tick() {
        ticks += 1
        checkQuitOnClose()
        if ticks % 15 == 0 { checkPressure() }   // 每 30 秒
    }

    // MARK: 关窗即退出

    private func checkQuitOnClose() {
        let list = Prefs.shared.quitOnClose
        guard !list.isEmpty else { lastCounts = [:]; return }
        let apps = Activity.userApps().filter { list.contains($0.bundleIdentifier ?? "") }
        guard !apps.isEmpty else { return }
        let pids = apps.map(\.processIdentifier)
        DispatchQueue.global(qos: .utility).async {
            let ax = Dictionary(uniqueKeysWithValues: pids.map { ($0, Windows.reliableWindowCount(pid: $0)) })
            let titled = Windows.pidsWithTitledWindows()
            DispatchQueue.main.async {
                for app in apps {
                    let pid = app.processIdentifier
                    guard let axCount = ax[pid] ?? nil else { continue }   // 读不到就什么都不做
                    let n = max(axCount, titled.contains(pid) ? 1 : 0)
                    if n > 0 {
                        self.lastCounts[pid] = n; self.zeroStreak[pid] = 0; continue
                    }
                    // 只在“从有窗口变成没窗口”之后、连续两次确认为 0 时退出；刚启动还没开窗口的不算
                    guard (self.lastCounts[pid] ?? 0) > 0 else { continue }
                    self.zeroStreak[pid, default: 0] += 1
                    if self.zeroStreak[pid]! >= 2 && !app.isTerminated {
                        Activity.shared.quit(app)
                        self.hud.show("已退出 \(app.localizedName ?? "")（关闭了最后一个窗口）", icon: app.icon)
                        self.lastCounts[pid] = 0; self.zeroStreak[pid] = 0
                    }
                }
                self.lastCounts = self.lastCounts.filter { pids.contains($0.key) }
                self.zeroStreak = self.zeroStreak.filter { pids.contains($0.key) }
            }
        }
    }

    // MARK: 连按两次 ⌘Q

    /// 由键盘拦截调用；返回 true 吞掉这次 ⌘Q
    func interceptCommandQ() -> Bool {
        guard Prefs.shared.doubleQProtected, let app = NSWorkspace.shared.frontmostApplication,
              Prefs.shared.isProtected(app.bundleIdentifier) else { return false }
        let pid = app.processIdentifier
        if let l = lastQ, l.pid == pid, Date().timeIntervalSince(l.t) < 1.0 {
            lastQ = nil
            hud.hide()
            return false
        }
        lastQ = (pid, Date())
        hud.show("再按一次 ⌘Q 退出 \(app.localizedName ?? "")", icon: app.icon)
        return true
    }

    // MARK: 内存压力

    private func checkPressure() {
        guard Prefs.shared.pressureAlert else { return }
        let p = SystemStats.shared.now.pressure
        pressureStreak = p >= 2 ? pressureStreak + 1 : 0
        guard pressureStreak >= 2, Date().timeIntervalSince(lastPressureAlert ?? .distantPast) > 1800 else { return }
        lastPressureAlert = Date()
        let apps = Activity.userApps()
        let stats = sampler.sample(apps: apps.map(\.processIdentifier))
        let top = apps.sorted { (stats[$0.processIdentifier]?.memory ?? 0) > (stats[$1.processIdentifier]?.memory ?? 0) }.prefix(3)
        let content = UNMutableNotificationContent()
        content.title = p >= 4 ? "内存严重不足" : "内存压力偏高"
        content.body = "最占内存的是 " + top.map { "\($0.localizedName ?? "") \(Fmt.bytes(stats[$0.processIdentifier]?.memory ?? 0))" }
            .joined(separator: "、") + "。清掉不用的应用能让 Mac 变快。"
        content.categoryIdentifier = "pressure"
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert]) { ok, _ in
            guard ok else { return }
            c.add(UNNotificationRequest(identifier: "pressure", content: content, trigger: nil))
        }
    }
}

/// 屏幕下方的小提示条
@MainActor
final class HUD {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(_ text: String, icon: NSImage?) {
        let p = panel ?? make()
        panel = p
        let host = NSHostingView(rootView:
            HStack(spacing: 8) {
                if let icon { Image(nsImage: icon).resizable().frame(width: 20, height: 20) }
                Text(text).font(.system(size: 13, weight: .medium))
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .liquid(Capsule(), strong: true)
            .padding(glassMargin)
            .fixedSize()
        )
        let size = host.fittingSize
        p.contentView = host
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
        let vf = screen.visibleFrame
        p.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.minY + 120, width: size.width, height: size.height), display: true)
        p.alphaValue = 1
        p.orderFrontRegardless()
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: w)
    }

    func hide() {
        guard let p = panel else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; p.animator().alphaValue = 0 }) { p.orderOut(nil) }
    }

    private func make() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)))
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.ignoresMouseEvents = true
        return p
    }
}
