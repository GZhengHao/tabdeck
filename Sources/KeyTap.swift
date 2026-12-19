// 全局键盘拦截（CGEventTap，需要“辅助功能”权限）
import AppKit

final class KeyTap {
    /// 返回 true 表示吞掉这个事件
    var handler: ((CGEventType, CGEvent) -> Bool)?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    var isRunning: Bool { tap != nil }
    /// 录制快捷键时暂停拦截
    var paused = false

    func start() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<KeyTap>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            if !me.paused, let h = me.handler, h(type, event) { return nil }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: cb,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }
}

enum Keys {
    static let tab: Int64 = 48, esc: Int64 = 53, ret: Int64 = 36, enter: Int64 = 76, space: Int64 = 49
    static let left: Int64 = 123, right: Int64 = 124, down: Int64 = 125, up: Int64 = 126
    static let q: Int64 = 12, w: Int64 = 13, m: Int64 = 46, h: Int64 = 4, f: Int64 = 3, p: Int64 = 35
    static let grave: Int64 = 50, delete: Int64 = 51
}
