// TabDeck — 按窗口切换的 ⌘Tab，外加 iOS 式的后台应用管理
import AppKit
import SwiftUI
import Combine

@main
struct TabDeckApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    // 菜单栏面板由 StatusPanelController 自己管理（MenuBarExtra 会强加一整块窗口背景）
    var body: some Scene {
        Settings { EmptyView() }
    }
}

final class PermissionState: ObservableObject {
    @Published var accessibility = false
    @Published var screen = false
}

enum Permissions {
    static func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }
    static func requestScreen() {
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let tap = KeyTap()
    private let switcher = Switcher()
    private let manager = Manager()
    private let idle = IdleWatcher()
    private let rules = AppRules()
    let perms = PermissionState()
    private var settingsWindow: NSWindow?
    private var permTimer: Timer?
    private var bag = Set<AnyCancellable>()
    private var systemCmdTabDisabled = false

    func applicationDidFinishLaunching(_ n: Notification) {
        statusPanel = StatusPanelController(perms: perms, actions: MenuActions(
            openManager: { [weak self] in self?.openManagerFromMenu() },
            openSettings: { [weak self] in self?.statusPanel?.close(); self?.showSettings() }))
        installSignalHandlers()

        tap.handler = { [weak self] type, e in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.handleKey(type, e) }
        }

        perms.accessibility = AXIsProcessTrusted()
        perms.screen = Thumbnails.hasPermission
        if perms.accessibility {
            startTap()
        } else {
            Permissions.requestAccessibility()
            showSettings()
        }
        // 权限可能在任何时候被打开或关闭
        permTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollPermissions() }
        }

        Prefs.shared.$switcherHotkey.sink { [weak self] hk in
            DispatchQueue.main.async { self?.applySystemCmdTab(hk) }
        }.store(in: &bag)

        SystemStats.shared.start()
        rules.start()
        idle.onOpenManager = { [weak self] in self?.manager.show() }
        idle.start()
        Updater.shared.start()
    }

    func applicationWillTerminate(_ n: Notification) {
        Private.setSystemCommandTab(enabled: true)
    }

    // MARK: 键盘

    private func handleKey(_ type: CGEventType, _ e: CGEvent) -> Bool {
        if switcher.active { return switcher.handle(type, e) }
        if type == .keyDown && e.getIntegerValueField(.keyboardEventKeycode) == Keys.q
            && Hotkey.mods(from: e.flags) == Hotkey.cmd && e.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            if rules.interceptCommandQ() { return true }
        }
        if type == .keyDown {
            let hk = Prefs.shared.managerHotkey
            let code = e.getIntegerValueField(.keyboardEventKeycode)
            if code == Int64(hk.keyCode) && Hotkey.mods(from: e.flags) == hk.mods {
                if e.getIntegerValueField(.keyboardEventAutorepeat) == 0 { manager.toggle() }
                return true
            }
        }
        return switcher.handle(type, e)
    }

    private func startTap() {
        if tap.start() {
            applySystemCmdTab(Prefs.shared.switcherHotkey)
        }
    }

    private func applySystemCmdTab(_ hk: Hotkey) {
        let takeOver = tap.isRunning && hk.keyCode == 48 && hk.mods & Hotkey.cmd != 0
        if takeOver != systemCmdTabDisabled {
            Private.setSystemCommandTab(enabled: !takeOver)
            systemCmdTabDisabled = takeOver
        }
    }

    private func pollPermissions() {
        let ax = AXIsProcessTrusted()
        if ax != perms.accessibility { perms.accessibility = ax }
        let sc = Thumbnails.hasPermission
        if sc != perms.screen { perms.screen = sc }
        if ax && !tap.isRunning { startTap() }
    }

    /// 被 kill / Ctrl-C 时也要把系统 ⌘Tab 还回去
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig) { s in
                Private.setSystemCommandTab(enabled: true)
                signal(s, SIG_DFL)
                raise(s)
            }
        }
        atexit { Private.setSystemCommandTab(enabled: true) }
    }

    private var statusPanel: StatusPanelController?

    func openManagerFromMenu() {
        // 先让菜单栏面板收起，再打开大面板
        statusPanel?.close()
        DispatchQueue.main.async { self.manager.show() }
    }

    // MARK: 设置窗口

    func showSettings() {
        if settingsWindow == nil {
            let view = SettingsView(perms: perms) { [weak self] pause in self?.tap.paused = pause }
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.title = "TabDeck 设置"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
