// 设置：全部存在 UserDefaults，界面通过 ObservableObject 绑定
import AppKit
import Combine

struct Hotkey: Codable, Equatable {
    static let cmd: UInt = 1, opt: UInt = 2, ctrl: UInt = 4, shift: UInt = 8

    var keyCode: UInt16
    var mods: UInt
    var keyName: String

    static let commandTab = Hotkey(keyCode: 48, mods: cmd, keyName: "Tab")
    static let optionTab = Hotkey(keyCode: 48, mods: opt, keyName: "Tab")
    static let commandShiftEsc = Hotkey(keyCode: 53, mods: cmd | shift, keyName: "Esc")

    var display: String {
        var s = ""
        if mods & Hotkey.ctrl != 0 { s += "⌃" }
        if mods & Hotkey.opt != 0 { s += "⌥" }
        if mods & Hotkey.shift != 0 { s += "⇧" }
        if mods & Hotkey.cmd != 0 { s += "⌘" }
        return s + keyName
    }

    static func mods(from f: CGEventFlags) -> UInt {
        var m: UInt = 0
        if f.contains(.maskCommand) { m |= cmd }
        if f.contains(.maskAlternate) { m |= opt }
        if f.contains(.maskControl) { m |= ctrl }
        if f.contains(.maskShift) { m |= shift }
        return m
    }

    static func mods(from f: NSEvent.ModifierFlags) -> UInt {
        var m: UInt = 0
        if f.contains(.command) { m |= cmd }
        if f.contains(.option) { m |= opt }
        if f.contains(.control) { m |= ctrl }
        if f.contains(.shift) { m |= shift }
        return m
    }

    static func name(for event: NSEvent) -> String {
        let special: [UInt16: String] = [
            48: "Tab", 49: "Space", 53: "Esc", 36: "↩", 51: "⌫", 50: "`",
            123: "←", 124: "→", 125: "↓", 126: "↑",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
            98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        ]
        if let n = special[event.keyCode] { return n }
        return (event.charactersIgnoringModifiers ?? "?").uppercased()
    }
}

enum SwitchMode: String, CaseIterable, Identifiable {
    case windows, apps
    var id: String { rawValue }
    var title: String { self == .windows ? "按窗口" : "按应用" }
}

enum CardStyle: String, CaseIterable, Identifiable {
    case thumbnails, icons
    var id: String { rawValue }
    var title: String { self == .thumbnails ? "窗口缩略图" : "大图标（类似系统）" }
}

final class Prefs: ObservableObject {
    static let shared = Prefs()
    private let d = UserDefaults.standard

    @Published var switcherHotkey: Hotkey { didSet { save(switcherHotkey, "switcherHotkey") } }
    @Published var managerHotkey: Hotkey { didSet { save(managerHotkey, "managerHotkey") } }
    @Published var mode: SwitchMode { didSet { d.set(mode.rawValue, forKey: "mode") } }
    @Published var cardStyle: CardStyle { didSet { d.set(cardStyle.rawValue, forKey: "cardStyle") } }
    @Published var showWindowless: Bool { didSet { d.set(showWindowless, forKey: "showWindowless") } }
    @Published var showMinimized: Bool { didSet { d.set(showMinimized, forKey: "showMinimized") } }
    @Published var onlyCurrentScreen: Bool { didSet { d.set(onlyCurrentScreen, forKey: "onlyCurrentScreen") } }
    @Published var showDelay: Double { didSet { d.set(showDelay, forKey: "showDelay") } }
    @Published var excluded: [String] { didSet { d.set(excluded, forKey: "excluded") } }   // 不在切换器中显示
    @Published var protected: [String] { didSet { d.set(protected, forKey: "protected") } } // 批量清理时跳过
    @Published var idleHours: Double { didSet { d.set(idleHours, forKey: "idleHours") } }  // 0 = 关闭
    @Published var idleNotify: Bool { didSet { d.set(idleNotify, forKey: "idleNotify") } }
    @Published var autoQuitIdleWindowless: Bool { didSet { d.set(autoQuitIdleWindowless, forKey: "autoQuitIdleWindowless") } }
    @Published var menuBarCount: Bool { didSet { d.set(menuBarCount, forKey: "menuBarCount") } }
    @Published var quitOnClose: [String] { didSet { d.set(quitOnClose, forKey: "quitOnClose") } }   // 关掉最后一个窗口就退出
    @Published var doubleQProtected: Bool { didSet { d.set(doubleQProtected, forKey: "doubleQProtected") } }
    @Published var pressureAlert: Bool { didSet { d.set(pressureAlert, forKey: "pressureAlert") } }

    private init() {
        let d = UserDefaults.standard
        func load<T: Decodable>(_ k: String) -> T? {
            d.data(forKey: k).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        switcherHotkey = load("switcherHotkey") ?? .commandTab
        managerHotkey = load("managerHotkey") ?? .commandShiftEsc
        mode = SwitchMode(rawValue: d.string(forKey: "mode") ?? "") ?? .windows
        cardStyle = CardStyle(rawValue: d.string(forKey: "cardStyle") ?? "") ?? .thumbnails
        showWindowless = d.object(forKey: "showWindowless") as? Bool ?? true
        showMinimized = d.object(forKey: "showMinimized") as? Bool ?? true
        onlyCurrentScreen = d.object(forKey: "onlyCurrentScreen") as? Bool ?? false
        showDelay = d.object(forKey: "showDelay") as? Double ?? 0.12
        excluded = d.stringArray(forKey: "excluded") ?? []
        protected = d.stringArray(forKey: "protected") ?? ["com.apple.finder"]
        idleHours = d.object(forKey: "idleHours") as? Double ?? 2
        idleNotify = d.object(forKey: "idleNotify") as? Bool ?? true
        autoQuitIdleWindowless = d.object(forKey: "autoQuitIdleWindowless") as? Bool ?? false
        menuBarCount = d.object(forKey: "menuBarCount") as? Bool ?? true
        quitOnClose = d.stringArray(forKey: "quitOnClose") ?? []
        doubleQProtected = d.object(forKey: "doubleQProtected") as? Bool ?? true
        pressureAlert = d.object(forKey: "pressureAlert") as? Bool ?? true
    }

    private func save<T: Encodable>(_ v: T, _ k: String) {
        d.set(try? JSONEncoder().encode(v), forKey: k)
    }

    func isProtected(_ bundleID: String?) -> Bool {
        guard let b = bundleID else { return false }
        return protected.contains(b)
    }

    func toggleQuitOnClose(_ bundleID: String?) {
        guard let b = bundleID else { return }
        if let i = quitOnClose.firstIndex(of: b) { quitOnClose.remove(at: i) } else { quitOnClose.append(b) }
    }

    func toggleProtected(_ bundleID: String?) {
        guard let b = bundleID else { return }
        if let i = protected.firstIndex(of: b) { protected.remove(at: i) } else { protected.append(b) }
    }
}
