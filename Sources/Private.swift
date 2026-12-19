// 私有 API：运行时用 dlsym 查找，找不到就退回公开 API，不会因为系统更新而无法启动。
// 这些都是 AltTab、Rectangle 等开源工具长期在用的接口。
import AppKit
import ApplicationServices

enum Private {
    private static let handle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT

    private static func sym<T>(_ name: String, as: T.Type) -> T? {
        guard let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    // AXUIElement → CGWindowID
    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindowFn = sym("_AXUIElementGetWindow", as: GetWindowFn.self)

    static func windowID(of el: AXUIElement) -> CGWindowID? {
        guard let f = getWindowFn else { return nil }
        var wid: CGWindowID = 0
        return f(el, &wid) == .success && wid != 0 ? wid : nil
    }

    // 系统 ⌘Tab（symbolic hotkey 1 = ⌘Tab，2 = ⇧⌘Tab）
    private typealias SetSymHotKeyFn = @convention(c) (Int32, Bool) -> Int32
    private static let setSymHotKeyFn = sym("CGSSetSymbolicHotKeyEnabled", as: SetSymHotKeyFn.self)

    static func setSystemCommandTab(enabled: Bool) {
        _ = setSymHotKeyFn?(1, enabled)
        _ = setSymHotKeyFn?(2, enabled)
    }

    // 把指定窗口带到最前（macOS 14 起公开的 activate 对后台应用常常无效）
    private typealias SetFrontFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> Int32
    private typealias PostEventFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> Int32
    private static let setFrontFn = sym("_SLPSSetFrontProcessWithOptions", as: SetFrontFn.self)
    private static let postEventFn = sym("SLPSPostEventRecordTo", as: PostEventFn.self)

    private typealias GetPSNFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private static let getPSNFn = sym("GetProcessForPID", as: GetPSNFn.self)

    /// 返回 false 表示私有接口不可用，调用方应退回公开 API
    @discardableResult
    static func bringToFront(pid: pid_t, windowID: CGWindowID?) -> Bool {
        guard let setFront = setFrontFn, let getPSN = getPSNFn else { return false }
        var psn = ProcessSerialNumber()
        guard getPSN(pid, &psn) == noErr else { return false }
        let wid = windowID ?? 0
        // 0x200 = userGenerated，0x100 = allWindows
        guard setFront(&psn, wid, wid == 0 ? 0x100 : 0x200) == 0 else { return false }
        if wid != 0, let post = postEventFn {
            var bytes = [UInt8](repeating: 0, count: 0xf8)
            bytes[0x04] = 0xf8
            bytes[0x3a] = 0x10
            var w = wid
            withUnsafeBytes(of: &w) { raw in for i in 0..<4 { bytes[0x3c + i] = raw[i] } }
            for i in 0..<0x10 { bytes[0x20 + i] = 0xff }
            bytes[0x08] = 0x01
            _ = bytes.withUnsafeMutableBufferPointer { post(&psn, $0.baseAddress!) }
            bytes[0x08] = 0x02
            _ = bytes.withUnsafeMutableBufferPointer { post(&psn, $0.baseAddress!) }
        }
        return true
    }

    // 窗口属于哪些桌面（Space）。被应用“关掉”但只是藏起来的窗口不属于任何桌面
    private typealias MainConnFn = @convention(c) () -> Int32
    private typealias SpacesForWindowsFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private static let mainConnFn = sym("CGSMainConnectionID", as: MainConnFn.self)
    private static let spacesFn = sym("CGSCopySpacesForWindows", as: SpacesForWindowsFn.self)

    private typealias DisplaySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private static let displaySpacesFn = sym("CGSCopyManagedDisplaySpaces", as: DisplaySpacesFn.self)

    /// 每块屏幕当前显示的桌面
    static func currentSpaceIDs() -> Set<UInt64>? {
        guard let conn = mainConnFn, let f = displaySpacesFn,
              let ds = f(conn())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        var r = Set<UInt64>()
        for d in ds {
            if let cur = d["Current Space"] as? [String: Any], let id = cur["ManagedSpaceID"] as? NSNumber { r.insert(id.uint64Value) }
        }
        return r.isEmpty ? nil : r
    }

    /// 不在屏幕上的窗口，是真的在“其他桌面”，还是已经被应用关掉 / 藏起来了？
    /// 属于当前桌面却不在屏幕上 = 关掉了（最小化的窗口由辅助功能 API 单独处理）。接口不可用时按“在其他桌面”处理
    static func isOnOtherSpace(_ wid: CGWindowID, current: Set<UInt64>?) -> Bool {
        guard let current, let conn = mainConnFn, let f = spacesFn,
              let r = f(conn(), 0x7, [NSNumber(value: wid)] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return true }
        let spaces = Set(r.map(\.uint64Value))
        return !spaces.isEmpty && !spaces.isSubset(of: current)
    }

    // 进程的“负责进程”：Safari 的网页进程、各种 Helper 会归到主应用，用于统计真实内存占用
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsibleFn = sym("responsibility_get_pid_responsible_for_pid", as: ResponsibleFn.self)

    static func responsiblePID(_ pid: pid_t) -> pid_t? {
        guard let f = responsibleFn else { return nil }
        let r = f(pid)
        return r > 0 ? r : nil
    }
}
