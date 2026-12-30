// 菜单栏面板：点开就能看到所有在跑的应用，左右滑一下（或点 ✕）直接清掉
import AppKit
import SwiftUI

/// 一行的滑动位移。每行一个独立对象：手指移动时只有这一行重画，
/// 不会带着整个面板（所有玻璃模块、曲线、其他行）一起重算
@MainActor
final class RowSwipe: ObservableObject {
    @Published var dx: CGFloat = 0
}

@MainActor
final class MenuModel: ObservableObject {
    static let shared = MenuModel()

    @Published var apps: [BgApp] = []
    private var swipes: [pid_t: RowSwipe] = [:]
    private var lastDrag: TimeInterval = 0
    /// 正在滑动：这期间暂停定时刷新，把主线程让给手势。按时间判断，手势被系统打断也不会卡在“滑动中”
    var isSwiping: Bool { ProcessInfo.processInfo.systemUptime - lastDrag < 0.5 }

    func swipe(_ pid: pid_t) -> RowSwipe {
        if let s = swipes[pid] { return s }
        let s = RowSwipe(); swipes[pid] = s
        return s
    }
    @Published var leaving = Set<pid_t>()
    @Published var toast: (text: String, recs: [QuitRecord])?
    @Published var sort: BgSort = BgSort(rawValue: UserDefaults.standard.string(forKey: "menuSort") ?? "") ?? .recent {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "menuSort"); apps = sorted(apps) }
    }
    var hovered: pid_t?
    var onDismiss: (() -> Void)?

    func sorted(_ l: [BgApp]) -> [BgApp] {
        switch sort {
        case .recent: return l.sorted { $0.idle < $1.idle }
        case .memory: return l.sorted { $0.stats.memory > $1.stats.memory }
        case .cpu: return l.sorted { $0.stats.cpu > $1.stats.cpu }
        case .gpu: return l.sorted { $0.stats.gpu > $1.stats.gpu }
        case .name: return l.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private let sampler = ProcSampler()      // 只在 sampleQueue 上用
    private let sampleQueue = DispatchQueue(label: "TabDeck.menu.sample", qos: .userInitiated)
    private var sampling = false
    private var timer: Timer?
    private var scrollMonitor: Any?
    private var swipeTarget: pid_t?
    private var swipeDecided = false
    private var raw: [pid_t: CGFloat] = [:]
    private var toastID = UUID()

    var totalMemory: UInt64 { apps.reduce(0) { $0 + $1.stats.memory } }
    var frontPID: pid_t? { apps.first(where: \.isPrevious)?.pid }

    var cleanableAll: [BgApp] { apps.filter { !$0.isPrevious && !Prefs.shared.isProtected($0.bundleID) } }
    var windowless: [BgApp] { cleanableAll.filter { $0.windows == 0 } }
    var idle: [BgApp] {
        let h = max(Prefs.shared.idleHours, 0.5)
        return cleanableAll.filter { $0.idle >= h * 3600 }
    }

    // MARK: 生命周期

    func appear() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in if self?.isSwiping == false { self?.refresh() } }
        }
        if scrollMonitor == nil {
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                guard let self else { return e }
                return self.scroll(e) ? nil : e
            }
        }
    }

    func disappear() {
        timer?.invalidate(); timer = nil
        if let m = scrollMonitor { NSEvent.removeMonitor(m); scrollMonitor = nil }
        swipes = [:]; raw = [:]
    }

    func refresh() {
        // 先用已有数据立刻显示，再到后台扫描进程和窗口（要几到几十毫秒，放主线程会掉帧）
        if Set(apps.map(\.pid)) != Set(Activity.userApps().map(\.processIdentifier)) { rebuild(stats: nil, counts: nil) }
        guard !sampling else { return }
        sampling = true
        let pids = apps.map(\.pid)
        sampleQueue.async { [sampler] in
            let stats = sampler.sample(apps: pids)
            let counts = Windows.windowCounts(pids: pids)
            DispatchQueue.main.async { self.finishSampling(stats, counts) }
        }
    }

    private func finishSampling(_ stats: [pid_t: ProcStats], _ counts: [pid_t: Int]) {
        // 结果回来时手指还在滑：等滑完再更新列表，免得行在手指下面跳
        if isSwiping {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.finishSampling(stats, counts) }
            return
        }
        sampling = false
        rebuild(stats: stats, counts: counts)
    }

    /// stats / counts 为 nil 时沿用上一次的数据。整个列表只发布一次
    private func rebuild(stats: [pid_t: ProcStats]?, counts: [pid_t: Int]?) {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let old = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let list = Activity.userApps().filter { !leaving.contains($0.processIdentifier) }.map { app in
            let pid = app.processIdentifier, o = old[pid]
            return BgApp(pid: pid, app: app, name: app.localizedName ?? "?", bundleID: app.bundleIdentifier,
                         icon: o?.icon ?? app.icon ?? NSImage(size: .zero),
                         windows: counts.map { $0[pid] ?? o?.windows ?? -1 } ?? o?.windows ?? -1,
                         idle: pid == front ? 0 : Activity.shared.idleSeconds(app),
                         stats: stats?[pid] ?? o?.stats ?? ProcStats(), frontWindow: nil, isPrevious: pid == front)
        }
        apps = sorted(list)
    }

    // MARK: 操作

    func quit(_ list: [BgApp], force: Bool = false, label: String) {
        guard !list.isEmpty else { return }
        var recs: [QuitRecord] = []
        for a in list {
            Activity.shared.quit(a.app, force: force)
            if let r = Activity.shared.recentlyQuit.first(where: { $0.bundleURL == a.app.bundleURL }) { recs.append(r) }
            leaving.insert(a.pid)
        }
        withAnimation(.snappy) { apps.removeAll { a in list.contains { $0.pid == a.pid } } }
        showToast(label, recs)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            list.forEach { self?.leaving.remove($0.pid) }
        }
    }

    func showToast(_ text: String, _ recs: [QuitRecord]) {
        let id = UUID(); toastID = id
        withAnimation(.snappy) { toast = (text, recs) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if self?.toastID == id { withAnimation(.snappy) { self?.toast = nil } }
        }
    }

    func undo() {
        guard let t = toast else { return }
        Activity.shared.reopen(t.recs)
        withAnimation(.snappy) { toast = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.refresh() }
    }

    func switchTo(_ a: BgApp) {
        onDismiss?()
        if a.app.isHidden { a.app.unhide() }
        if a.windows == 0, let url = a.app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
        }
        if !Private.bringToFront(pid: a.pid, windowID: nil) { a.app.activate() }
    }

    // MARK: 左右滑

    static let threshold: CGFloat = 80

    /// 拖动中的位移。右滑 = 退出，左滑 = 保护 / 取消保护
    func drag(_ pid: pid_t, _ dx: CGFloat) {
        let protected = Prefs.shared.isProtected(apps.first { $0.pid == pid }?.bundleID)
        // 受保护的应用往右只能拉动一点点，有“拉不动”的手感
        lastDrag = ProcessInfo.processInfo.systemUptime
        swipe(pid).dx = (protected && dx > 0) ? dx * 0.25 : dx
    }

    func release(_ pid: pid_t) {
        raw[pid] = nil
        let s = swipe(pid)
        guard let a = apps.first(where: { $0.pid == pid }) else { swipes[pid] = nil; return }
        let dx = s.dx
        let protected = Prefs.shared.isProtected(a.bundleID)
        if dx > Self.threshold * (protected ? 0.25 : 1) && !protected {
            withAnimation(.easeIn(duration: 0.18)) { s.dx = 460 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                self.quit([a], label: "已退出 \(a.name)")
                self.swipes[pid] = nil   // 不把 dx 归零，免得消失动画里又弹回来；应用没退成的话会用新的对象
            }
            return
        }
        if dx < -Self.threshold {
            Prefs.shared.toggleProtected(a.bundleID)
            let now = Prefs.shared.isProtected(a.bundleID)
            showToast(now ? "已保护 \(a.name)：一键清理时会跳过" : "已取消保护 \(a.name)", [])
        } else if protected && dx >= Self.threshold * 0.25 {
            NSSound.beep()
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { s.dx = 0 }
    }

    /// 触控板两指横扫：横向为主时接管，纵向交给列表滚动
    private func scroll(_ e: NSEvent) -> Bool {
        guard e.hasPreciseScrollingDeltas else { return false }
        if e.phase == .mayBegin || e.phase == .began {
            swipeTarget = hovered; swipeDecided = false
            return false
        }
        if e.momentumPhase != [] { return swipeTarget != nil && swipeDecided }
        guard let pid = swipeTarget else { return false }
        if !swipeDecided {
            if abs(e.scrollingDeltaX) < 0.5 && abs(e.scrollingDeltaY) < 0.5 { return false }
            if abs(e.scrollingDeltaY) >= abs(e.scrollingDeltaX) { swipeTarget = nil; return false }
            swipeDecided = true
        }
        if e.phase == .ended || e.phase == .cancelled {
            release(pid); swipeTarget = nil; swipeDecided = false
            return true
        }
        let fingerDX = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
        raw[pid, default: 0] += fingerDX
        drag(pid, raw[pid] ?? 0)
        return true
    }
}

// MARK: - 视图

struct MenuPanel: View {
    @ObservedObject var m = MenuModel.shared
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var activity = Activity.shared
    @ObservedObject var sys = SystemStats.shared
    @ObservedObject var perms: PermissionState
    let actions: MenuActions

    /// 模块之间留出的缝：缝里是桌面本身，和控制中心一样
    static let gap: CGFloat = 10

    var body: some View {
        content
            .overlay(alignment: .bottom) { toast.padding(.bottom, 58) }
            .animation(.snappy, value: m.toast?.text)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Self.gap) {
            header
            if !perms.accessibility { permissionBanner }
            UpdateBanner()
            SystemOverview(sys: sys, apps: m.apps, onSort: { m.sort = $0 })
            quickClean
            appList
            if !activity.recentlyQuit.isEmpty { recent }
            footer
        }
        .padding(8)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Circle().fill(accent.gradient))
                .shadow(color: accent.opacity(0.45), radius: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text("TabDeck").font(.system(size: 14, weight: .semibold))
                HStack(spacing: 5) {
                    StatusDot(on: perms.accessibility)
                    Text("\(m.apps.count) 个应用 · \(Fmt.bytes(m.totalMemory))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
            }
            Spacer()
            Text(prefs.switcherHotkey.display)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .help("窗口切换快捷键")
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .liquid(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var permissionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(warnColor)
            Text("需要开启“辅助功能”权限，⌘Tab 才能用").font(.caption)
            Spacer()
            Button("去开启") { Permissions.requestAccessibility() }.glassButton().controlSize(.small)
        }
        .padding(12)
        .liquid(RoundedRectangle(cornerRadius: 20, style: .continuous), tint: Color.yellow.opacity(0.15))
    }

    private var quickClean: some View {
        let h = max(prefs.idleHours, 0.5)
        return HStack(spacing: Self.gap) {
            CleanModule(title: "无窗口", symbol: "moon.zzz.fill", count: m.windowless.count, tint: accent) {
                m.quit(m.windowless, label: "已退出 \(m.windowless.count) 个无窗口应用")
            }
            .help("退出没有任何窗口、却还在后台运行的应用")
            CleanModule(title: "闲置 \(h.formatted())h+", symbol: "hourglass", count: m.idle.count, tint: accent) {
                m.quit(m.idle, label: "已退出 \(m.idle.count) 个闲置应用")
            }
            .help("退出超过 \(h.formatted()) 小时没用过的应用（可在设置里调整）")
            CleanModule(title: "全部清理", symbol: "xmark", count: m.cleanableAll.count, tint: .red) {
                m.quit(m.cleanableAll, label: "已退出 \(m.cleanableAll.count) 个应用")
            }
            .help("退出除了当前应用和受保护应用以外的全部应用")
        }
    }

    private var appList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("正在运行").font(.system(size: 12, weight: .semibold))
                Spacer()
                Picker("", selection: $m.sort) {
                    ForEach([BgSort.recent, .memory, .cpu, .gpu]) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.mini).fixedSize()
            }
            .padding(.horizontal, 6)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 2) {
                    ForEach(m.apps) { a in
                        AppRow(a: a, m: m, swipe: m.swipe(a.pid), protected: prefs.isProtected(a.bundleID), idleLimit: max(prefs.idleHours, 0.5) * 3600)
                            .transition(.asymmetric(insertion: .opacity, removal: .opacity.combined(with: .scale(scale: 0.9))))
                    }
                }
            }
            .frame(height: min(CGFloat(max(m.apps.count, 1)) * 46, 368))
            Text("右滑退出 · 左滑保护 · 单击切换 · 右键更多")
                .font(.system(size: 9)).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
        }
        .padding(8)
        .liquid(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var recent: some View {
        HStack(spacing: 8) {
            Text("最近退出").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(activity.recentlyQuit) { r in
                        Button { Activity.shared.reopen(r) } label: {
                            Image(nsImage: r.icon).resizable().frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help("重新打开 \(r.name)")
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .liquid(Capsule())
    }

    private var footer: some View {
        HStack(spacing: Self.gap) {
            Button { actions.openManager() } label: {
                Label("后台总览", systemImage: "square.grid.2x2")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14).frame(height: 34)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .liquid(Capsule(), interactive: true)
            .help("大屏幕查看所有应用（\(prefs.managerHotkey.display)）")
            Spacer()
            LiquidCircleButton(symbol: "gearshape") { actions.openSettings() }.help("设置")
            LiquidCircleButton(symbol: "power") { NSApp.terminate(nil) }.help("退出 TabDeck（恢复系统 ⌘Tab）")
        }
    }

    @ViewBuilder
    private var toast: some View {
        if let t = m.toast {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(accent)
                Text(t.text).font(.system(size: 12, weight: .medium)).lineLimit(1)
                if !t.recs.isEmpty {
                    Button("撤销") { m.undo() }
                        .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(accent)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .liquid(Capsule(), strong: true)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// 一键清理的小方块：一块独立的玻璃，按下有液态玻璃的回弹
struct CleanModule: View {
    let title: String
    let symbol: String
    let count: Int
    let tint: Color
    let action: () -> Void

    var body: some View {
        let on = count > 0
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(on ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(Color.secondary.opacity(0.5))))
                VStack(alignment: .leading, spacing: 0) {
                    Text("\(count)").font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(on ? .primary : .secondary)
                        .contentTransition(.numericText())
                    Text(title).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .liquid(RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: true)
        .disabled(!on)
    }
}

/// 有新版本时才出现的一条提示
struct UpdateBanner: View {
    @ObservedObject var updater = Updater.shared

    var body: some View {
        if let v = updater.latestVersion {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(accent)
                Text(text(v)).font(.caption).lineLimit(2)
                Spacer()
                Button(updater.isBusy ? "更新中…" : "更新") { Task { await updater.installLatest() } }
                    .glassButton().controlSize(.small).disabled(updater.isBusy)
            }
            .padding(12)
            .liquid(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func text(_ v: String) -> String {
        if case .failed(let m) = updater.state { return m }
        return "新版本 \(v) 可用，更新后自动重启"
    }
}

struct MenuActions {
    let openManager: () -> Void
    let openSettings: () -> Void
}

/// 一行：外层只负责滑动位移和露出的提示，内容在 AppRowContent 里，滑动时不会重建
struct AppRow: View {
    let a: BgApp
    let m: MenuModel                       // 不观察：数据由外面传进来，滑动只看 swipe
    @ObservedObject var swipe: RowSwipe
    let protected: Bool
    let idleLimit: TimeInterval

    var body: some View {
        let dx = swipe.dx
        let progress = min(1, max(0, abs(dx) - 24) / (MenuModel.threshold - 24))
        AppRowContent(a: a, m: m, protected: protected, idleLimit: idleLimit, swiping: dx != 0)
            .equatable()
            .offset(x: dx)
            .gesture(DragGesture(minimumDistance: 6)
                .onChanged { v in if abs(v.translation.width) > abs(v.translation.height) { m.drag(a.pid, v.translation.width) } }
                .onEnded { _ in m.release(a.pid) })
            .background {
                // 右滑露出左边的“退出”，左滑露出右边的“保护”。一直都在、只改透明度，滑动时不触发重新排版
                HStack {
                    hint(protected ? "lock.fill" : "xmark.circle.fill", protected ? "已保护" : "退出",
                         protected ? .secondary : .red, dx > 0 ? progress : 0)
                    Spacer()
                    hint(protected ? "lock.open.fill" : "lock.fill", protected ? "取消保护" : "保护", accent, dx < 0 ? progress : 0)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background((dx > 0 ? (protected ? Color.secondary : Color.red) : accent).opacity(0.30 * progress))
                .accessibilityHidden(true)
            }
            .frame(height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func hint(_ symbol: String, _ text: String, _ color: Color, _ p: CGFloat) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .opacity(Double(p))
        .scaleEffect(0.8 + 0.2 * p)
    }
}

struct AppRowContent: View, Equatable {
    let a: BgApp
    let m: MenuModel
    let protected: Bool
    let idleLimit: TimeInterval
    let swiping: Bool
    @State private var hover = false

    nonisolated static func == (l: Self, r: Self) -> Bool {
        l.a.pid == r.a.pid && l.a.name == r.a.name && l.a.icon === r.a.icon && l.a.windows == r.a.windows
            && l.a.isPrevious == r.a.isPrevious && l.a.idle == r.a.idle && l.a.stats.memory == r.a.stats.memory
            && l.a.stats.cpu == r.a.stats.cpu && l.a.stats.gpu == r.a.stats.gpu
            && l.protected == r.protected && l.idleLimit == r.idleLimit && l.swiping == r.swiping
    }

    private func metric(_ k: String, _ v: Double, warn: Double) -> some View {
        Text(String(format: "%@ %.0f%%", k, v))
            .foregroundStyle(v >= warn ? dangerColor : (v >= warn / 2 ? warnColor : .secondary))
    }

    private var rowFill: Color {
        if swiping { return Color(nsColor: .windowBackgroundColor) }   // 拖动时是一张实心卡片
        if hover { return Color.primary.opacity(0.07) }
        return a.isPrevious ? accent.opacity(0.16) : .clear
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: a.icon).resizable().frame(width: 28, height: 28)
                .opacity(a.windows == 0 ? 0.65 : 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(a.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    if protected { Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(.secondary) }
                    if a.windows == 0 { StateGlyph(state: .windowless) }
                }
                HStack(spacing: 6) {
                    Text(Fmt.bytes(a.stats.memory))
                    if a.stats.cpu >= 1 { metric("CPU", a.stats.cpu, warn: 50) }
                    if a.stats.gpu >= 1 { metric("GPU", a.stats.gpu, warn: 40) }
                    Text("·")
                    Text(a.isPrevious ? "正在使用" : Fmt.ago(a.idle))
                        .foregroundStyle(a.isPrevious ? accent : (a.idle >= idleLimit ? warnColor : .secondary))
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            if hover && !protected {
                Button { m.quit([a], label: "已退出 \(a.name)") } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("退出 \(a.name)")
                .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .contentShape(Rectangle())
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(rowFill))
        .animation(.easeOut(duration: 0.12), value: hover)
        .onHover { h in
            hover = h
            if h { m.hovered = a.pid } else if m.hovered == a.pid { m.hovered = nil }
        }
        .onTapGesture { m.switchTo(a) }
        .contextMenu {
            Button("切换到 \(a.name)") { m.switchTo(a) }
            Divider()
            Button("退出") { m.quit([a], label: "已退出 \(a.name)") }
            Button("强制退出") { m.quit([a], force: true, label: "已强制退出 \(a.name)") }
            Button(a.app.isHidden ? "显示" : "隐藏") { if a.app.isHidden { a.app.unhide() } else { a.app.hide() } }
            Divider()
            Button(protected ? "取消保护" : "保护（不会被清理）") { Prefs.shared.toggleProtected(a.bundleID) }
            Button(Prefs.shared.quitOnClose.contains(a.bundleID ?? "-") ? "✓ 关掉最后一个窗口时自动退出" : "关掉最后一个窗口时自动退出") {
                Prefs.shared.toggleQuitOnClose(a.bundleID)
            }
        }
    }
}
