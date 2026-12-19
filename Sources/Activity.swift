// 记录每个应用最后一次被使用的时间（MRU 顺序），并统计内存 / CPU
import AppKit
import Darwin

struct QuitRecord: Identifiable {
    let id = UUID()
    let name: String
    let bundleURL: URL
    let icon: NSImage
    let date: Date
}

final class Activity: ObservableObject {
    static let shared = Activity()

    /// pid → 最后一次在前台的时间
    private(set) var lastActive: [pid_t: Date] = [:]
    /// 最近使用的应用，最新的在前
    private(set) var mru: [pid_t] = []
    /// 由 TabDeck 退出的应用，用于“重新打开”
    @Published private(set) var recentlyQuit: [QuitRecord] = []
    /// 运行中的普通应用数量（菜单栏显示）
    @Published private(set) var runningCount = 0

    private init() {
        let ws = NSWorkspace.shared
        // 启动时：按屏幕上窗口的前后顺序估算一个初始 MRU
        var seen = Set<pid_t>()
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
                if let pid = w[kCGWindowOwnerPID as String] as? pid_t, seen.insert(pid).inserted { mru.append(pid) }
            }
        }
        if let front = ws.frontmostApplication?.processIdentifier {
            mru.removeAll { $0 == front }; mru.insert(front, at: 0)
            lastActive[front] = Date()
        }
        for app in ws.runningApplications where app.activationPolicy == .regular && !seen.contains(app.processIdentifier) {
            mru.append(app.processIdentifier)
        }

        let nc = ws.notificationCenter
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.touch(app.processIdentifier)
        }
        // 切走时也记一次：“最后使用时间”应是离开前台的那一刻
        nc.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.lastActive[app.processIdentifier] = Date()
            self?.persist(app.processIdentifier)
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.mru.removeAll { $0 == app.processIdentifier }
            self?.lastActive[app.processIdentifier] = nil
            self?.updateCount()
        }
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateCount()
        }
        updateCount()
    }

    /// 按 bundle ID 持久化“最后使用时间”，TabDeck 重启后不丢
    private var saved: [String: Double] = UserDefaults.standard.dictionary(forKey: "lastUsed") as? [String: Double] ?? [:]

    private func persist(_ pid: pid_t) {
        guard let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return }
        saved[b] = Date().timeIntervalSince1970
        UserDefaults.standard.set(saved, forKey: "lastUsed")
    }

    private func touch(_ pid: pid_t) {
        lastActive[pid] = Date()
        persist(pid)
        mru.removeAll { $0 == pid }
        mru.insert(pid, at: 0)
    }

    func updateCount() {
        runningCount = Self.userApps().count
    }

    func rank(_ pid: pid_t) -> Int { mru.firstIndex(of: pid) ?? Int.max / 2 }

    /// 最后使用时间；从未在 TabDeck 运行期间被激活过的，用启动时间
    func lastUsed(_ app: NSRunningApplication) -> Date? {
        if app.isActive { return Date() }
        if let d = lastActive[app.processIdentifier] { return d }
        // 用上次保存的时间，但不能早于这次启动（否则是上一次运行留下的）
        if let b = app.bundleIdentifier, let t = saved[b] {
            let d = Date(timeIntervalSince1970: t)
            if let l = app.launchDate { return max(d, l) }
            return d
        }
        return app.launchDate
    }

    func idleSeconds(_ app: NSRunningApplication) -> TimeInterval {
        guard let d = lastUsed(app) else { return 0 }
        return max(0, Date().timeIntervalSince(d))
    }

    /// 用户能看到的普通应用（不含 TabDeck 自己）
    static func userApps() -> [NSRunningApplication] {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != me && !$0.isTerminated
        }
    }

    // MARK: 退出与重新打开

    func quit(_ app: NSRunningApplication, force: Bool = false) {
        if let url = app.bundleURL {
            let rec = QuitRecord(name: app.localizedName ?? url.deletingPathExtension().lastPathComponent,
                                 bundleURL: url, icon: app.icon ?? NSWorkspace.shared.icon(forFile: url.path), date: Date())
            recentlyQuit.removeAll { $0.bundleURL == url }
            recentlyQuit.insert(rec, at: 0)
            if recentlyQuit.count > 12 { recentlyQuit.removeLast(recentlyQuit.count - 12) }
        }
        if force { app.forceTerminate() } else { app.terminate() }
    }

    func reopen(_ rec: QuitRecord) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.openApplication(at: rec.bundleURL, configuration: cfg) { _, _ in }
        recentlyQuit.removeAll { $0.id == rec.id }
    }

    func reopen(_ recs: [QuitRecord]) { recs.forEach(reopen) }
}

// MARK: - 内存 / CPU

struct ProcStats {
    var memory: UInt64 = 0   // 字节（物理内存占用，含子进程和 Helper）
    var cpu: Double = 0      // 百分比，100 = 一个核心满载
    var gpu: Double = 0      // 占整块 GPU 的百分比
}

final class ProcSampler {
    private var lastCPU: [pid_t: UInt64] = [:]   // 纳秒
    private var lastGPU: [pid_t: UInt64] = [:]   // 纳秒
    private var lastSample: Date?
    private let timebase: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom)
    }()

    /// 把所有进程按“归属的应用”汇总
    func sample(apps: [pid_t]) -> [pid_t: ProcStats] {
        let appSet = Set(apps)
        var result: [pid_t: ProcStats] = [:]
        var cpuNow: [pid_t: UInt64] = [:]

        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return result }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let n = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
        }
        let all = pids.prefix(Int(max(0, n))).filter { $0 > 0 }

        var parent: [pid_t: pid_t] = [:]
        for pid in all {
            var info = proc_bsdinfo()
            let sz = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sz) == sz { parent[pid] = pid_t(info.pbi_ppid) }
        }

        func owner(_ pid: pid_t) -> pid_t? {
            if appSet.contains(pid) { return pid }
            if let r = Private.responsiblePID(pid), appSet.contains(r) { return r }
            var p = pid, hops = 0
            while let pp = parent[p], pp > 1, hops < 16 {
                if appSet.contains(pp) { return pp }
                p = pp; hops += 1
            }
            return nil
        }

        for pid in all {
            guard let o = owner(pid) else { continue }
            var ri = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard ok == 0 else { continue }
            var s = result[o] ?? ProcStats()
            s.memory += ri.ri_phys_footprint
            result[o] = s
            let ns = UInt64(Double(ri.ri_user_time + ri.ri_system_time) * timebase)
            cpuNow[pid] = ns
        }

        let now = Date()
        if let last = lastSample {
            let dt = now.timeIntervalSince(last) * 1e9
            if dt > 0 {
                var perOwner: [pid_t: Double] = [:]
                for (pid, ns) in cpuNow {
                    guard let prev = lastCPU[pid], ns >= prev, let o = owner(pid) else { continue }
                    perOwner[o, default: 0] += Double(ns - prev) / dt * 100
                }
                for (o, c) in perOwner { result[o, default: ProcStats()].cpu = c }
            }
        }
        // GPU：按进程累计的 GPU 时间求差，归到所属应用（Chrome 的 GPU 进程算到 Chrome 头上）
        let gpuNow = SystemStats.gpuTimeByPID()
        if let last = lastSample {
            let dt = now.timeIntervalSince(last) * 1e9
            if dt > 0 {
                var perOwner: [pid_t: Double] = [:]
                for (pid, ns) in gpuNow {
                    guard let prev = lastGPU[pid], ns >= prev, let o = owner(pid) else { continue }
                    perOwner[o, default: 0] += Double(ns - prev) / dt * 100
                }
                for (o, g) in perOwner { result[o, default: ProcStats()].gpu = min(g, 100) }
            }
        }
        lastGPU = gpuNow
        lastCPU = cpuNow
        lastSample = now
        return result
    }
}

enum Fmt {
    static func bytes(_ b: UInt64) -> String {
        let mb = Double(b) / 1_048_576
        if mb >= 1024 { return String(format: "%.1f GB", mb / 1024) }
        return String(format: "%.0f MB", mb)
    }

    static func ago(_ s: TimeInterval) -> String {
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        if s < 86400 { return "\(Int(s / 3600)) 小时前" }
        return "\(Int(s / 86400)) 天前"
    }
}
