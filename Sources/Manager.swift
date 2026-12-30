// 后台管理：像 iOS / Android 的多任务界面一样，一眼看到所有在跑的应用，上滑或点 ✕ 退出，一键清理
import AppKit
import SwiftUI

struct BgApp: Identifiable {
    var id: pid_t { pid }
    let pid: pid_t
    let app: NSRunningApplication
    let name: String
    let bundleID: String?
    let icon: NSImage
    var windows: Int
    var idle: TimeInterval
    var stats: ProcStats
    var frontWindow: CGWindowID?
    var isPrevious: Bool          // 打开面板前正在用的应用
}

enum BgSort: String, CaseIterable, Identifiable {
    case recent, memory, cpu, gpu, name
    var id: String { rawValue }
    var title: String {
        switch self { case .recent: "最近"; case .memory: "内存"; case .cpu: "CPU"; case .gpu: "GPU"; case .name: "名称" }
    }
}

@MainActor
final class ManagerModel: ObservableObject {
    @Published var apps: [BgApp] = []
    @Published var sort: BgSort = .recent
    @Published var selected: pid_t?
    @Published var swipe: [pid_t: CGFloat] = [:]
    @Published var toast: (String, [QuitRecord])?
    var previousPID: pid_t?
    var hoveredPID: pid_t?

    var sorted: [BgApp] {
        switch sort {
        case .recent: return apps.sorted { $0.idle < $1.idle }
        case .memory: return apps.sorted { $0.stats.memory > $1.stats.memory }
        case .cpu: return apps.sorted { $0.stats.cpu > $1.stats.cpu }
        case .gpu: return apps.sorted { $0.stats.gpu > $1.stats.gpu }
        case .name: return apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    var totalMemory: UInt64 { apps.reduce(0) { $0 + $1.stats.memory } }
}

@MainActor
final class Manager {
    let model = ManagerModel()
    private var panel: ManagerPanel?
    private var hosting: ManagerHostingView?
    private let sampler = ProcSampler()
    private var timer: Timer?
    private var keyMonitor: Any?
    var isVisible: Bool { panel?.isVisible == true }

    func toggle() { isVisible ? hide() : show() }

    func show() {
        model.previousPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        model.toast = nil
        refresh(full: true)
        let p = panel ?? makePanel()
        panel = p
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main!
        let vf = screen.visibleFrame
        let w = min(vf.width * 0.86, 1240) + glassMargin * 2, h = min(vf.height * 0.82, 820) + glassMargin * 2
        p.setFrame(NSRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h).integral, display: true)
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(full: false) }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.isVisible else { return e }
            return self.key(e) ? nil : e
        }
    }

    func hide(activatePrevious: Bool = true) {
        timer?.invalidate(); timer = nil
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        panel?.orderOut(nil)
        if activatePrevious, let pid = model.previousPID, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            app.activate()
        }
    }

    func refresh(full: Bool) {
        let running = Activity.userApps()
        let pids = running.map(\.processIdentifier)
        let stats = sampler.sample(apps: pids)
        let fronts = Windows.frontWindowIDs()
        let old = Dictionary(model.apps.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        model.apps = running.map { app in
            let pid = app.processIdentifier
            return BgApp(pid: pid, app: app, name: app.localizedName ?? "?", bundleID: app.bundleIdentifier,
                         icon: app.icon ?? NSImage(size: .zero), windows: old[pid]?.windows ?? -1,
                         idle: pid == model.previousPID ? 0 : Activity.shared.idleSeconds(app),
                         stats: stats[pid] ?? ProcStats(), frontWindow: fronts[pid],
                         isPrevious: pid == model.previousPID)
        }
        // 窗口数需要跨进程调用，放到后台
        DispatchQueue.global(qos: .userInitiated).async {
            let counts = Windows.windowCounts(pids: pids)
            DispatchQueue.main.async {
                for i in self.model.apps.indices { self.model.apps[i].windows = counts[self.model.apps[i].pid] ?? 0 }
            }
        }
        if full, Thumbnails.hasPermission {
            Thumbnails.shared.refresh(Array(fronts.values), maxSide: 420)
        }
        if model.selected == nil || !model.apps.contains(where: { $0.pid == model.selected }) {
            model.selected = model.sorted.first?.pid
        }
    }

    // MARK: 操作

    func quit(_ pids: [pid_t], force: Bool = false, label: String) {
        let targets = model.apps.filter { pids.contains($0.pid) }
        guard !targets.isEmpty else { return }
        var recs: [QuitRecord] = []
        for a in targets {
            Activity.shared.quit(a.app, force: force)
            if let r = Activity.shared.recentlyQuit.first(where: { $0.bundleURL == a.app.bundleURL }) { recs.append(r) }
        }
        withAnimation(.easeOut(duration: 0.2)) {
            model.apps.removeAll { pids.contains($0.pid) }
        }
        model.toast = (label, recs)
        let toastID = label + "\(Date().timeIntervalSince1970)"
        currentToast = toastID
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            if self?.currentToast == toastID { self?.model.toast = nil }
        }
        if model.selected.map({ pids.contains($0) }) == true { model.selected = model.sorted.first?.pid }
    }
    private var currentToast = ""

    func quitOne(_ a: BgApp, force: Bool = false) {
        quit([a.pid], force: force, label: "已退出 \(a.name)")
    }

    var cleanableAll: [BgApp] {
        model.apps.filter { !$0.isPrevious && !Prefs.shared.isProtected($0.bundleID) }
    }
    var cleanableWindowless: [BgApp] { cleanableAll.filter { $0.windows == 0 } }
    var cleanableIdle: [BgApp] {
        let h = max(Prefs.shared.idleHours, 0.5)
        return cleanableAll.filter { $0.idle >= h * 3600 }
    }

    func switchTo(_ a: BgApp) {
        hide(activatePrevious: false)
        if a.app.isHidden { a.app.unhide() }
        if !Private.bringToFront(pid: a.pid, windowID: a.frontWindow) { a.app.activate() }
        if a.windows == 0, let url = a.app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
        }
    }

    // MARK: 键盘

    private func key(_ e: NSEvent) -> Bool {
        let list = model.sorted
        let idx = list.firstIndex { $0.pid == model.selected } ?? 0
        let cols = hosting?.columns ?? 4
        func sel(_ i: Int) { if list.indices.contains(i) { model.selected = list[i].pid } }
        switch Int64(e.keyCode) {
        case Keys.esc: hide()
        case Keys.left: sel(idx - 1)
        case Keys.right, Keys.tab: sel(idx + 1)
        case Keys.down: sel(idx + cols)
        case Keys.ret, Keys.enter, Keys.space: if list.indices.contains(idx) { switchTo(list[idx]) }
        case Keys.up, Keys.delete, Keys.q, Keys.w:
            if Int64(e.keyCode) == Keys.up && idx >= cols { sel(idx - cols); return true }
            if list.indices.contains(idx) {
                let a = list[idx]
                if Prefs.shared.isProtected(a.bundleID) { NSSound.beep(); return true }
                let next = list.indices.contains(idx + 1) ? list[idx + 1].pid : (idx > 0 ? list[idx - 1].pid : nil)
                quitOne(a)
                model.selected = next
            }
        case Keys.p: if list.indices.contains(idx) { Prefs.shared.toggleProtected(list[idx].bundleID) }
        default:
            if e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "z", let t = model.toast {
                Activity.shared.reopen(t.1); model.toast = nil; return true
            }
            return false
        }
        return true
    }

    private func makePanel() -> ManagerPanel {
        let p = ManagerPanel(contentRect: .zero, styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: false)
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.hidesOnDeactivate = true
        p.onResign = { [weak self] in self?.hide(activatePrevious: false) }
        let host = ManagerHostingView(rootView: AnyView(
            ManagerView(model: model, manager: self)
                .liquid(RoundedRectangle(cornerRadius: 34, style: .continuous))
                .padding(glassMargin)
        ))
        host.manager = self
        host.sizingOptions = []            // 窗口大小自己定，省掉每次变化时的整体重新测量
        hosting = host
        p.contentView = host
        return p
    }
}

final class ManagerPanel: NSPanel {
    var onResign: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func resignKey() { super.resignKey(); onResign?() }
}

final class ManagerHostingView: NSHostingView<AnyView> {
    weak var manager: Manager?
    var columns: Int { max(1, Int((bounds.width - 48 + 14) / (ManagerView.cardW + 14))) }
    private var accum: CGFloat = 0
    private var fired = false
    private var target: pid_t?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    required init(rootView: AnyView) { super.init(rootView: rootView) }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError() }

    /// 在卡片上两指上滑 = 退出；其他情况正常滚动
    override func scrollWheel(with e: NSEvent) {
        guard let mgr = manager else { return super.scrollWheel(with: e) }
        if e.phase == .began {
            accum = 0; fired = false
            target = abs(e.scrollingDeltaY) > abs(e.scrollingDeltaX) ? mgr.model.hoveredPID : nil
        }
        guard let pid = target, e.hasPreciseScrollingDeltas, e.momentumPhase == [] else {
            return super.scrollWheel(with: e)
        }
        let fingerUp = e.isDirectionInvertedFromDevice ? -e.scrollingDeltaY : e.scrollingDeltaY
        accum += fingerUp
        if accum < -20 && !fired { target = nil; mgr.model.swipe[pid] = nil; return super.scrollWheel(with: e) }
        if !fired {
            mgr.model.swipe[pid] = -max(0, accum)
            if accum > 110, let a = mgr.model.apps.first(where: { $0.pid == pid }) {
                fired = true
                if Prefs.shared.isProtected(a.bundleID) {
                    NSSound.beep()
                    withAnimation(.spring(duration: 0.3)) { mgr.model.swipe[pid] = nil }
                } else {
                    withAnimation(.easeIn(duration: 0.2)) { mgr.model.swipe[pid] = -600 }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        mgr.quitOne(a); mgr.model.swipe[pid] = nil
                    }
                }
            }
        }
        if e.phase == .ended || e.phase == .cancelled {
            if !fired { withAnimation(.spring(duration: 0.3)) { mgr.model.swipe[pid] = nil } }
            target = nil
        }
    }
}


// MARK: - 视图

struct ManagerView: View {
    static let cardW: CGFloat = 210
    @ObservedObject var model: ManagerModel
    let manager: Manager
    @ObservedObject private var thumbs = Thumbnails.shared
    @ObservedObject private var prefs = Prefs.shared
    @ObservedObject private var activity = Activity.shared

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 12)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cardW, maximum: Self.cardW), spacing: 14)], spacing: 16) {
                    ForEach(model.sorted) { a in card(a) }
                }
                .padding(.horizontal, 24).padding(.vertical, 8)
                .animation(.easeOut(duration: 0.2), value: model.apps.map(\.pid))
            }
            if !activity.recentlyQuit.isEmpty { recent.padding(.horizontal, 24).padding(.top, 6) }
            bottom.padding(.horizontal, 24).padding(.vertical, 16)
        }
        .overlay(alignment: .bottom) { toast.padding(.bottom, 76) }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("后台应用").font(.system(size: 22, weight: .bold))
                Text("\(model.apps.count) 个应用正在运行 · 共占用 \(Fmt.bytes(model.totalMemory)) 内存")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: $model.sort) {
                ForEach(BgSort.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).frame(width: 260).labelsHidden()
        }
    }

    @ViewBuilder
    private func card(_ a: BgApp) -> some View {
        let sel = model.selected == a.pid
        let protected = prefs.isProtected(a.bundleID)
        let idleLong = a.idle >= max(prefs.idleHours, 0.5) * 3600
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06))
                if let id = a.frontWindow, let img = thumbs.images[id] {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).padding(6)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    Image(nsImage: a.icon).resizable().frame(width: 40, height: 40).shadow(radius: 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(4)
                } else {
                    Image(nsImage: a.icon).resizable().frame(width: 76, height: 76)
                }
            }
            .frame(height: 128)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    if protected { Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(.secondary) }
                    Text(a.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    if a.isPrevious { tag("正在使用", .green) }
                    else if a.windows == 0 { tag("无窗口", warnColor) }
                }
                HStack(spacing: 8) {
                    Label(Fmt.bytes(a.stats.memory), systemImage: "memorychip")
                    if a.stats.cpu >= 1 { Label(String(format: "%.0f%%", a.stats.cpu), systemImage: "cpu") }
                    if a.stats.gpu >= 1 { Label(String(format: "GPU %.0f%%", a.stats.gpu), systemImage: "cube.transparent") }
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11)).foregroundStyle(a.stats.cpu > 50 ? dangerColor : .secondary)
                HStack(spacing: 8) {
                    Text(a.isPrevious ? "前台" : Fmt.ago(a.idle)).foregroundStyle(idleLong ? warnColor : .secondary)
                    Text(a.windows < 0 ? "" : "\(a.windows) 个窗口")
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(width: Self.cardW)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous).fill(sel ? accent.opacity(0.14) : Color.primary.opacity(0.04))
            RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(sel ? accent.opacity(0.75) : Color.primary.opacity(0.06), lineWidth: 1)
        }
        .overlay(alignment: .topTrailing) {
            if !protected {
                Button { manager.quitOne(a) } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 22, height: 22)
                        .background(Circle().fill(.thickMaterial))
                }
                .buttonStyle(.plain).padding(6).help("退出（也可以两指上滑卡片）")
            }
        }
        .offset(y: model.swipe[a.pid] ?? 0)
        .opacity(1 + Double(model.swipe[a.pid] ?? 0) / 500)
        .contentShape(Rectangle())
        .onHover { h in if h { model.hoveredPID = a.pid; model.selected = a.pid } else if model.hoveredPID == a.pid { model.hoveredPID = nil } }
        .onTapGesture(count: 2) { manager.switchTo(a) }
        .onTapGesture { model.selected = a.pid }
        .contextMenu {
            Button("切换到 \(a.name)") { manager.switchTo(a) }
            Divider()
            Button("退出") { manager.quitOne(a) }
            Button("强制退出") { manager.quitOne(a, force: true) }
            Button(a.app.isHidden ? "显示" : "隐藏") { if a.app.isHidden { a.app.unhide() } else { a.app.hide() } }
            Divider()
            Button(protected ? "取消保护" : "保护（一键清理时跳过）") { prefs.toggleProtected(a.bundleID) }
            if let url = a.app.bundleURL {
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    private func tag(_ s: String, _ c: Color) -> some View {
        Text(s).font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(Capsule().fill(c.opacity(0.18))).foregroundStyle(c)
            .fixedSize()
    }

    private var recent: some View {
        HStack(spacing: 8) {
            Text("最近退出").font(.system(size: 11)).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(activity.recentlyQuit) { r in
                        Button { Activity.shared.reopen(r) } label: {
                            Image(nsImage: r.icon).resizable().frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain).help("重新打开 \(r.name)（\(Fmt.ago(Date().timeIntervalSince(r.date)))退出）")
                    }
                }
            }
        }
        .frame(height: 26)
    }

    private var bottom: some View {
        let windowless = manager.cleanableWindowless
        let idle = manager.cleanableIdle
        let all = manager.cleanableAll
        let h = max(prefs.idleHours, 0.5)
        return HStack(spacing: 10) {
            Text("Esc 关闭 · ↩ 切换 · ↑/⌫ 退出 · P 保护 · ⌘Z 撤销")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
            Spacer()
            GlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button("清理无窗口（\(windowless.count)）") {
                        manager.quit(windowless.map(\.pid), label: "已退出 \(windowless.count) 个无窗口应用")
                    }
                    .glassButton().disabled(windowless.isEmpty)
                    Button("清理闲置超 \(h.formatted()) 小时（\(idle.count)）") {
                        manager.quit(idle.map(\.pid), label: "已退出 \(idle.count) 个闲置应用")
                    }
                    .glassButton().disabled(idle.isEmpty)
                    Button {
                        manager.quit(all.map(\.pid), label: "已退出 \(all.count) 个应用")
                    } label: {
                        Label("全部清理（\(all.count)）", systemImage: "xmark.circle.fill")
                    }
                    .glassProminentButton().tint(.red).disabled(all.isEmpty)
                    .help("退出除了当前正在用的、和受保护应用以外的所有应用。有未保存内容的应用会照常询问。")
                }
            }
            .controlSize(.large)
        }
    }

    @ViewBuilder
    private var toast: some View {
        if let t = model.toast {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(t.0)
                if !t.1.isEmpty {
                    Button("撤销（重新打开）") { Activity.shared.reopen(t.1); model.toast = nil }
                        .buttonStyle(.borderless).foregroundStyle(.green)
                }
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 16).padding(.vertical, 10)
            .liquid(Capsule(), strong: true)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
