// 切换器：按住修饰键 + 连按触发键循环选择，松开修饰键切换过去
import AppKit
import SwiftUI

@MainActor
final class SwitcherModel: ObservableObject {
    @Published var items: [SwitchItem] = []
    @Published var selected = 0
    @Published var hovered: Int?
    @Published var swipeOffset: [String: CGFloat] = [:]
    @Published var rows: [[Int]] = []
    @Published var widths: [CGFloat] = []
    /// 面板打开时鼠标若正好停在某张卡片上，不能抢走键盘的选择；鼠标真的移动后才响应悬停
    var mouseOrigin: NSPoint = .zero
    var mouseArmed: Bool {
        let p = NSEvent.mouseLocation
        return hypot(p.x - mouseOrigin.x, p.y - mouseOrigin.y) > 4
    }
    @Published var style: CardStyle = .thumbnails
    @Published var hint: String?

    var current: SwitchItem? { items.indices.contains(selected) ? items[selected] : nil }
}

@MainActor
final class Switcher {
    let model = SwitcherModel()
    private var panel: NSPanel?
    private var hosting: SwitcherHostingView?
    private(set) var active = false
    private var holdMods: UInt = 0
    private var pendingCommit = false
    private var loading = false
    private var showWork: DispatchWorkItem?
    private var generation = 0

    // MARK: 键盘

    /// 由 KeyTap 在主线程调用；返回 true 吞掉事件
    func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        let prefs = Prefs.shared
        let code = e.getIntegerValueField(.keyboardEventKeycode)
        let mods = Hotkey.mods(from: e.flags)
        let hk = prefs.switcherHotkey

        if !active {
            guard type == .keyDown, code == Int64(hk.keyCode) else { return false }
            // 精确匹配；若快捷键本身不含 ⇧，多按 ⇧ 表示反向
            let extra = mods & ~hk.mods
            guard mods & hk.mods == hk.mods, extra == 0 || (extra == Hotkey.shift && hk.mods & Hotkey.shift == 0) else { return false }
            begin(reverse: extra == Hotkey.shift)
            return true
        }

        switch type {
        case .flagsChanged:
            if mods & holdMods != holdMods { commit() }
            return false
        case .keyUp:
            return true
        case .keyDown:
            let shift = mods & Hotkey.shift != 0 && hk.mods & Hotkey.shift == 0
            switch code {
            case Int64(hk.keyCode): move(shift ? -1 : 1)
            case Keys.grave: cycleSameApp(reverse: shift)
            case Keys.esc: cancel()
            case Keys.ret, Keys.enter, Keys.space: commit()
            case Keys.left: move(-1)
            case Keys.right: move(1)
            case Keys.up: moveRow(-1)
            case Keys.down: moveRow(1)
            case Keys.q: act(.quit)
            case Keys.w: act(.close)
            case Keys.m: act(.minimize)
            case Keys.h: act(.hide)
            case Keys.f: act(.fullscreen)
            case Keys.p: act(.protect)
            default: break
            }
            return true   // 切换器打开时，按键都不传给前台应用
        default:
            return false
        }
    }

    // MARK: 生命周期

    func begin(reverse: Bool) {
        active = true
        pendingCommit = false
        holdMods = Prefs.shared.switcherHotkey.mods
        if holdMods == 0 { holdMods = Hotkey.cmd }
        generation += 1
        let gen = generation
        loading = true
        let snap = PrefsSnapshot.current()
        model.style = Prefs.shared.cardStyle == .thumbnails && Thumbnails.hasPermission ? .thumbnails : .icons
        model.hint = nil
        model.swipeOffset = [:]

        DispatchQueue.global(qos: .userInteractive).async {
            let items = Windows.snapshot(prefs: snap)
            DispatchQueue.main.async {
                guard gen == self.generation, self.active else { return }
                self.loading = false
                self.model.items = items
                self.model.selected = items.count > 1 ? (reverse ? items.count - 1 : 1) : 0
                if self.pendingCommit { self.commit(); return }
                if self.panel?.isVisible == true { self.layout() }
            }
        }

        // 快速按一下就松开：不显示面板，直接切到上一个窗口（与系统一致）
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active, gen == self.generation else { return }
            if self.loading {
                // 列表还没好，稍后再试
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                    guard let self, self.active, gen == self.generation else { return }
                    self.show()
                }
            } else {
                self.show()
            }
        }
        showWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Prefs.shared.showDelay, execute: work)
    }

    private func show() {
        if loading {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
                guard let self, self.active else { return }
                self.show()
            }
            return
        }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        model.mouseOrigin = NSEvent.mouseLocation
        layout()
        panel.orderFrontRegardless()
        let ids = model.items.compactMap(\.windowID)
        if model.style == .thumbnails {
            Thumbnails.shared.refresh(ids)
        }
    }

    func commit() {
        guard active else { return }
        if loading { pendingCommit = true; return }
        let item = model.current
        close()
        if let item { Windows.focus(item) }
    }

    func cancel() { close() }

    private func close() {
        active = false
        showWork?.cancel()
        panel?.orderOut(nil)
        model.hovered = nil
        let keep = Set(model.items.compactMap(\.windowID))
        Thumbnails.shared.forget(except: keep)
    }

    // MARK: 选择

    private func move(_ d: Int) {
        guard !model.items.isEmpty else { return }
        model.selected = (model.selected + d + model.items.count) % model.items.count
    }

    /// 上下移动：去相邻一行里水平位置最接近的卡片
    private func moveRow(_ d: Int) {
        let rows = model.rows
        guard let r = rows.firstIndex(where: { $0.contains(model.selected) }) else { return }
        let t = r + d
        guard rows.indices.contains(t) else { return }
        func center(_ row: [Int], _ i: Int) -> CGFloat {
            let total = row.reduce(CGFloat(0)) { $0 + model.widths[$1] }
            var x = -total / 2
            for j in row { if j == i { return x + model.widths[j] / 2 }; x += model.widths[j] }
            return 0
        }
        let cx = center(rows[r], model.selected)
        if let best = rows[t].min(by: { abs(center(rows[t], $0) - cx) < abs(center(rows[t], $1) - cx) }) {
            model.selected = best
        }
    }

    /// ⌘` ：只在同一应用的窗口间切换
    private func cycleSameApp(reverse: Bool) {
        guard let cur = model.current else { return }
        let n = model.items.count
        for step in 1..<max(n, 1) {
            let i = (model.selected + (reverse ? -step : step) % n + n) % n
            if model.items[i].pid == cur.pid { model.selected = i; return }
        }
    }

    func select(_ i: Int) { model.selected = i }

    func click(_ i: Int) {
        model.selected = i
        commit()
    }

    // MARK: 操作

    enum Action { case quit, forceQuit, close, minimize, hide, fullscreen, protect }

    func act(_ a: Action, index: Int? = nil) {
        let i = index ?? model.selected
        guard model.items.indices.contains(i) else { return }
        let item = model.items[i]
        switch a {
        case .quit, .forceQuit:
            if Prefs.shared.isProtected(item.bundleID) && a == .quit {
                flash("\(item.appName) 在保护名单中（P 键可取消保护）"); return
            }
            Activity.shared.quit(item.app, force: a == .forceQuit)
            remove { $0.pid == item.pid }
            flash("已退出 \(item.appName)")
        case .close:
            if Windows.close(item) {
                remove { $0.id == item.id }
            } else {
                flash(item.windowID == nil ? "这个应用没有窗口，按 Q 退出应用" : "这个窗口在其他桌面，切过去后再关闭")
            }
        case .minimize:
            Windows.minimize(item)
            flash(item.state == .minimized ? "已恢复" : "已最小化")
        case .hide:
            let wasHidden = item.app.isHidden
            Windows.toggleHide(item)
            flash(wasHidden ? "已显示 \(item.appName)" : "已隐藏 \(item.appName)")
        case .fullscreen:
            Windows.toggleFullscreen(item)
        case .protect:
            Prefs.shared.toggleProtected(item.bundleID)
            flash(Prefs.shared.isProtected(item.bundleID) ? "已保护 \(item.appName)：一键清理时会跳过" : "已取消保护 \(item.appName)")
        }
    }

    private func remove(where pred: (SwitchItem) -> Bool) {
        let sel = model.selected
        model.items.removeAll(where: pred)
        if model.items.isEmpty { close(); return }
        model.selected = min(sel, model.items.count - 1)
        layout()
    }

    private func flash(_ s: String) {
        model.hint = s
        let cur = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            if self?.model.hint == cur { self?.model.hint = nil }
        }
    }

    // MARK: 面板

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)))
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false                 // 玻璃自带阴影
        p.hidesOnDeactivate = false
        p.isMovable = false
        let host = SwitcherHostingView(rootView: AnyView(
            SwitcherView(model: model, switcher: self)
                .liquid(RoundedRectangle(cornerRadius: 30, style: .continuous))
                .padding(glassMargin)
        ))
        host.switcher = self
        host.sizingOptions = []            // 窗口大小自己定，省掉每次变化时的整体重新测量
        hosting = host
        p.contentView = host
        return p
    }

    private func layout() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main!
        let vf = screen.visibleFrame
        let m = SwitcherMetrics(style: model.style)

        // 卡片宽度跟随窗口真实比例（固定行高），像照片墙一样排
        let widths = model.items.map { m.cardWidth(for: $0) }
        let maxW = min(vf.width * 0.92, 1800) - m.pad * 2
        var rows: [[Int]] = [], cur: [Int] = [], curW: CGFloat = 0
        for (i, w) in widths.enumerated() {
            let add = (cur.isEmpty ? 0 : m.gap) + w
            if !cur.isEmpty && curW + add > maxW { rows.append(cur); cur = []; curW = 0 }
            curW += (cur.isEmpty ? 0 : m.gap) + w
            cur.append(i)
        }
        if !cur.isEmpty { rows.append(cur) }
        if rows.isEmpty { rows = [[]] }
        model.widths = widths
        model.rows = rows

        let rowW = rows.map { r in r.reduce(CGFloat(0)) { $0 + widths[$1] } + CGFloat(max(0, r.count - 1)) * m.gap }
        let maxRows = max(1, Int((vf.height * 0.86 - m.pad * 2 - m.footer + m.gap) / (m.cardH + m.gap)))
        let vis = min(rows.count, maxRows)
        let w = max(rowW.max() ?? 0, 360) + m.pad * 2
        let h = CGFloat(vis) * m.cardH + CGFloat(vis - 1) * m.gap + m.pad * 2 + m.footer
        let fw = w + glassMargin * 2, fh = h + glassMargin * 2
        panel.setFrame(NSRect(x: vf.midX - fw / 2, y: vf.midY - fh / 2, width: fw, height: fh).integral, display: true)
    }
}

struct SwitcherMetrics {
    let style: CardStyle
    let gap: CGFloat = 6
    let pad: CGFloat = 14
    let footer: CGFloat = 40
    let inset: CGFloat = 8
    var thumbH: CGFloat { 122 }
    var cardH: CGFloat { style == .thumbnails ? thumbH + inset * 2 + 24 : 132 }

    func cardWidth(for item: SwitchItem) -> CGFloat {
        guard style == .thumbnails else { return 112 }
        var aspect: CGFloat = 1.5
        if let f = item.frame, f.height > 0 { aspect = f.width / f.height }
        if item.windowID == nil { aspect = 1.1 }
        return min(max(thumbH * min(max(aspect, 0.6), 2.4), 128), 300) + inset * 2
    }
}

/// 无激活面板也要接收鼠标；两指上滑退出应用（像 iOS 多任务那样）
final class SwitcherHostingView: NSHostingView<AnyView> {
    weak var switcher: Switcher?
    private var accum: CGFloat = 0
    private var fired = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    required init(rootView: AnyView) { super.init(rootView: rootView) }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError() }

    override func scrollWheel(with e: NSEvent) {
        guard let sw = switcher, let i = sw.model.hovered, sw.model.items.indices.contains(i) else { return }
        let id = sw.model.items[i].id
        if e.phase == .began { accum = 0; fired = false }
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 10
        let fingerUp = e.isDirectionInvertedFromDevice ? -dy : dy
        accum += fingerUp
        if !fired {
            sw.model.swipeOffset[id] = -max(0, accum)
            if accum > 90 {
                fired = true
                withAnimation(.easeIn(duration: 0.18)) { sw.model.swipeOffset[id] = -400 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    sw.act(.quit, index: sw.model.items.firstIndex { $0.id == id })
                    sw.model.swipeOffset[id] = nil
                }
            }
        }
        if e.phase == .ended || e.phase == .cancelled || (e.phase == [] && e.momentumPhase == []) {
            if !fired { withAnimation(.spring(duration: 0.25)) { sw.model.swipeOffset[id] = nil } }
            if e.phase != [] { accum = 0 }
        }
    }
}

// MARK: - 视图

struct SwitcherView: View {
    @ObservedObject var model: SwitcherModel
    let switcher: Switcher
    @ObservedObject private var thumbs = Thumbnails.shared
    @ObservedObject private var prefs = Prefs.shared

    var body: some View {
        let m = SwitcherMetrics(style: model.style)
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: m.gap) {
                        ForEach(Array(model.rows.enumerated()), id: \.offset) { r, row in
                            HStack(spacing: m.gap) {
                                ForEach(row, id: \.self) { i in
                                    if model.items.indices.contains(i), model.widths.indices.contains(i) {
                                        card(model.items[i], index: i, width: model.widths[i], m: m)
                                    }
                                }
                            }
                            .id(r)
                        }
                    }
                    .padding(m.pad)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: model.selected) { _, s in
                    if let r = model.rows.firstIndex(where: { $0.contains(s) }) { proxy.scrollTo(r) }
                }
            }
            footer.frame(height: m.footer)
        }
    }

    @ViewBuilder
    private func card(_ item: SwitchItem, index i: Int, width w: CGFloat, m: SwitcherMetrics) -> some View {
        let sel = i == model.selected
        let hover = model.hovered == i
        let dim = item.state != .normal
        VStack(spacing: 6) {
            if model.style == .thumbnails {
                thumbnail(item, sel: sel, dim: dim)
                    .frame(width: w - m.inset * 2, height: m.thumbH)
                HStack(spacing: 5) {
                    Image(nsImage: item.icon).resizable().frame(width: 16, height: 16)
                    Text(item.title)
                        .font(.system(size: 11, weight: sel ? .semibold : .regular))
                        .foregroundStyle(sel ? Color.primary : Color.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    StateGlyph(state: item.state)
                }
                .frame(maxWidth: w - m.inset * 2, maxHeight: 18)
            } else {
                Image(nsImage: item.icon).resizable().frame(width: 72, height: 72)
                    .opacity(dim ? 0.6 : 1)
                    .shadow(color: sel ? accent.opacity(0.35) : .clear, radius: 10)
                    .padding(.top, 6)
                HStack(spacing: 4) {
                    Text(item.title)
                        .font(.system(size: 11, weight: sel ? .semibold : .regular))
                        .foregroundStyle(sel ? Color.primary : Color.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    StateGlyph(state: item.state)
                }
                .frame(maxWidth: w - 12)
            }
        }
        .padding(m.inset)
        .frame(width: w, height: m.cardH)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(sel ? accent.opacity(0.14) : Color.primary.opacity(hover ? 0.06 : 0))
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(accent.opacity(sel ? 0.75 : 0), lineWidth: 1)
        }
        .overlay(alignment: .topTrailing) {
            if hover && model.swipeOffset[item.id] == nil {
                HStack(spacing: 4) {
                    if item.ax != nil { miniButton("xmark", help: "关闭窗口（W）") { switcher.act(.close, index: i) } }
                    miniButton("power", help: "退出应用（Q），也可以在卡片上两指上滑") { switcher.act(.quit, index: i) }
                }
                .padding(4)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .topLeading) {
            if prefs.protected.contains(item.bundleID ?? "-") {
                Image(systemName: "lock.fill").font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary).frame(width: 18, height: 18)
                    .background(Circle().fill(.regularMaterial)).padding(6)
            }
        }
        .offset(y: model.swipeOffset[item.id] ?? 0)
        .opacity(1 + Double(model.swipeOffset[item.id] ?? 0) / 300)
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.12), value: sel)
        .animation(.easeOut(duration: 0.12), value: hover)
        .onHover { h in
            if h {
                guard model.mouseArmed else { return }
                model.hovered = i; switcher.select(i)
            } else if model.hovered == i { model.hovered = nil }
        }
        .onTapGesture { switcher.click(i) }
    }

    @ViewBuilder
    private func thumbnail(_ item: SwitchItem, sel: Bool, dim: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        ZStack {
            if let id = item.windowID, let img = thumbs.images[id] {
                Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .clipShape(shape)
                    .shadow(color: .black.opacity(0.28), radius: 6, y: 3)
                    .opacity(dim ? 0.55 : 1)
                    .transition(.opacity)
            } else {
                // 还没有缩略图（或没有窗口）：淡淡的底 + 大图标，尺寸和真缩略图一致，不会跳动
                shape.fill(Color.primary.opacity(0.05))
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
                Image(nsImage: item.icon).resizable().frame(width: 56, height: 56)
                    .opacity(item.state == .windowless ? 0.55 : 0.9)
            }
        }
        .animation(.easeOut(duration: 0.18), value: item.windowID.flatMap { thumbs.images[$0] } != nil)
    }

    private func miniButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9, weight: .bold))
                .foregroundStyle(.primary.opacity(0.8))
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassCard(in: Circle(), interactive: true)
        .help(help)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let h = model.hint {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(accent)
                Text(h).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 0)
            } else {
                if let cur = model.current {
                    Text(cur.appName).font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                    if cur.title != cur.appName {
                        Text(cur.title).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 12)
                HStack(spacing: 10) {
                    key("Q", "退出"); key("W", "关窗"); key("`", "同应用"); key("Esc", "取消")
                }
                .help("还有：M 最小化 · H 隐藏 · F 全屏 · P 保护 · 卡片上两指上滑退出")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
        .animation(.easeOut(duration: 0.15), value: model.hint)
    }

    private func key(_ k: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(k).font(.system(size: 10, weight: .semibold, design: .monospaced))
                .frame(minWidth: 14)
                .padding(.horizontal, 4).padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.primary.opacity(0.10)))
            Text(label)
        }
        .fixedSize()
    }
}
