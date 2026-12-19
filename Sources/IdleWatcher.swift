// 闲置提醒：应用很久没用时发通知；可选自动退出“闲置且没有窗口”的应用
import AppKit
import UserNotifications

@MainActor
final class IdleWatcher: NSObject, UNUserNotificationCenterDelegate {
    private var timer: Timer?
    private var notified = Set<pid_t>()   // 本轮闲置已经提醒过的
    var onOpenManager: (() -> Void)?

    func start() {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let quitAll = UNNotificationAction(identifier: "quitIdle", title: "全部退出", options: [])
        let open = UNNotificationAction(identifier: "open", title: "查看", options: [.foreground])
        c.setNotificationCategories([UNNotificationCategory(identifier: "idle", actions: [quitAll, open], intentIdentifiers: [])])
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    private var lastCandidates: [pid_t] = []

    func check() {
        let p = Prefs.shared
        guard p.idleHours > 0 else { return }
        let limit = p.idleHours * 3600
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let apps = Activity.userApps().filter {
            $0.processIdentifier != front && !p.isProtected($0.bundleIdentifier) && Activity.shared.idleSeconds($0) >= limit
        }
        // 重新被使用过的应用，下次闲置可以再提醒
        notified = notified.intersection(apps.map(\.processIdentifier))

        if p.autoQuitIdleWindowless {
            let counts = Windows.windowCounts(pids: apps.map(\.processIdentifier))
            for a in apps where counts[a.processIdentifier] == 0 { Activity.shared.quit(a) }
        }

        let fresh = apps.filter { !$0.isTerminated && !notified.contains($0.processIdentifier) }
        guard p.idleNotify, !fresh.isEmpty else { return }
        fresh.forEach { notified.insert($0.processIdentifier) }
        lastCandidates = apps.map(\.processIdentifier)

        let names = apps.prefix(4).compactMap(\.localizedName).joined(separator: "、")
        let content = UNMutableNotificationContent()
        content.title = "\(apps.count) 个应用已闲置超过 \(p.idleHours.formatted()) 小时"
        content.body = names + (apps.count > 4 ? " 等" : "") + "仍在后台运行。"
        content.categoryIdentifier = "idle"
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert]) { ok, _ in
            guard ok else { return }
            c.add(UNNotificationRequest(identifier: "idle", content: content, trigger: nil))
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        Task { @MainActor in
            if action == "quitIdle" {
                for pid in self.lastCandidates {
                    if let a = NSRunningApplication(processIdentifier: pid), !a.isTerminated { Activity.shared.quit(a) }
                }
            } else {
                self.onOpenManager?()
            }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
}
