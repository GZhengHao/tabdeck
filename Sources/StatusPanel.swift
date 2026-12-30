// 菜单栏面板：和系统控制中心一样，没有整块窗口背景，每个模块是一块独立的液态玻璃浮在桌面上
import AppKit
import SwiftUI
import Combine

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class StatusPanelController: NSObject, NSWindowDelegate {
    static let width: CGFloat = 356
    /// 窗口四周留出的透明边，让玻璃的阴影能完全淡出（边太窄阴影会被窗口边缘切出一道硬线）
    static let margin: CGFloat = glassMargin
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel: KeyPanel
    private var clickMonitor: Any?
    private var keyMonitor: Any?
    private var bag = Set<AnyCancellable>()

    init(perms: PermissionState, actions: MenuActions) {
        panel = KeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.level = .popUpMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false                 // 玻璃自带阴影
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.delegate = self
        let host = NSHostingView(rootView: AnyView(
            MenuPanel(perms: perms, actions: actions)
                .frame(width: Self.width)
                .padding(.horizontal, Self.margin)
                .padding(.bottom, Self.margin)
                .frame(maxHeight: .infinity, alignment: .top)
        ))
        host.sizingOptions = []        // 窗口大小由我们自己定；默认每次变化都会把整个面板重新量一遍，滑动会卡
        panel.contentView = host
        MenuModel.shared.onDismiss = { [weak self] in self?.close() }

        if let b = item.button {
            b.imagePosition = .imageLeading
            b.target = self
            b.action = #selector(toggle)
        }
        perms.$accessibility.combineLatest(Prefs.shared.$menuBarCount, Activity.shared.$runningCount)
            .sink { [weak self] ax, show, n in
                guard let b = self?.item.button else { return }
                let img = NSImage(systemSymbolName: ax ? "square.stack.3d.up.fill" : "exclamationmark.triangle",
                                  accessibilityDescription: "TabDeck")
                img?.isTemplate = true
                b.image = img
                b.title = show ? " \(n)" : ""
            }
            .store(in: &bag)
    }

    @objc func toggle() { panel.isVisible ? close() : open() }

    func open() {
        guard let b = item.button, let bw = b.window else { return }
        let r = bw.convertToScreen(b.convert(b.bounds, to: nil))
        let screen = bw.screen ?? NSScreen.main!
        let vf = screen.visibleFrame
        // 面板很高但透明处可以点穿；内容贴顶显示
        let h = vf.height - 6
        // 内容（不含透明边）贴着屏幕边缘至少留 6pt；透明边可以伸到屏幕外
        var x = r.midX - Self.width / 2
        x = min(max(x, vf.minX + 6), vf.maxX - Self.width - 6)
        panel.setFrame(NSRect(x: x - Self.margin, y: vf.maxY - 6 - h, width: Self.width + Self.margin * 2, height: h), display: true)
        MenuModel.shared.appear()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        b.highlight(true)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.close() }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { self?.close(); return nil }
            return e
        }
    }

    func close() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        item.button?.highlight(false)
        MenuModel.shared.disappear()
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }

    func windowDidResignKey(_ notification: Notification) { close() }
}
