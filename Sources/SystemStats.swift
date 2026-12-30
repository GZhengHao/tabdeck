// 系统概览：CPU、GPU、内存（含内存压力）、交换、网络、磁盘。全部是公开接口或 IOKit 公开属性，不需要 root
import AppKit
import Darwin
import IOKit

struct SysSnapshot {
    var cpu: Double = 0              // 0–100
    var gpu: Double = 0              // 0–100
    var memUsed: UInt64 = 0
    var memTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    var pressure = 1                 // 1 正常，2 警告，4 严重
    var swapUsed: UInt64 = 0
    var netIn: Double = 0            // 字节/秒
    var netOut: Double = 0
    var diskFree: Int64 = 0
    var diskTotal: Int64 = 0
    var cores: [Double] = []         // 每个核心 0–100
    var memApp: UInt64 = 0, memWired: UInt64 = 0, memCompressed: UInt64 = 0, memCached: UInt64 = 0
    var battery: Battery?
}

struct Battery {
    var percent: Int
    var charging: Bool
    var onPower: Bool
    var watts: Double            // 整机当前功耗
    var health: Int              // 最大容量占设计容量的百分比
    var cycles: Int
    var minutesLeft: Int?        // 放电时剩余分钟
}

@MainActor
final class SystemStats: ObservableObject {
    static let shared = SystemStats()
    static let historyLen = 60

    @Published private(set) var now = SysSnapshot()
    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var gpuHistory: [Double] = []
    @Published private(set) var memHistory: [Double] = []

    private var lastTicks: (busy: UInt64, total: UInt64)?
    private var lastCoreTicks: [(busy: UInt64, total: UInt64)] = []
    private var cores: [Double] = []
    private var lastNet: (i: UInt64, o: UInt64, t: Date)?
    private var timer: Timer?

    func start() {
        sample()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in if !MenuModel.shared.isSwiping { self?.sample() } }
        }
    }

    private var tick = 0

    func sample() {
        tick += 1
        var s = SysSnapshot()
        s.cpu = cpuUsage()
        s.cores = cores
        s.gpu = Self.gpuUtilization()
        let mem = Self.memory()
        (s.memUsed, s.pressure) = (mem.used, mem.pressure)
        (s.memApp, s.memWired, s.memCompressed, s.memCached) = (mem.app, mem.wired, mem.compressed, mem.cached)
        // 电池 10 秒、磁盘 30 秒刷新一次就够了
        s.battery = tick % 5 == 1 ? Self.battery() : now.battery
        s.swapUsed = Self.swap()
        (s.netIn, s.netOut) = netRates()
        if tick % 15 == 1, let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]) {
            s.diskFree = v.volumeAvailableCapacityForImportantUsage ?? 0
            s.diskTotal = Int64(v.volumeTotalCapacity ?? 0)
        } else {
            (s.diskFree, s.diskTotal) = (now.diskFree, now.diskTotal)
        }
        now = s
        func push(_ a: inout [Double], _ v: Double) { a.append(v); if a.count > Self.historyLen { a.removeFirst(a.count - Self.historyLen) } }
        push(&cpuHistory, s.cpu)
        push(&gpuHistory, s.gpu)
        push(&memHistory, Double(s.memUsed) / Double(max(s.memTotal, 1)) * 100)
    }

    // MARK: CPU

    private func cpuUsage() -> Double {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return now.cpu }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)) }
        var busy: UInt64 = 0, total: UInt64 = 0
        var perCore: [(busy: UInt64, total: UInt64)] = []
        for c in 0..<Int(count) {
            let base = c * Int(CPU_STATE_MAX)
            let user = UInt64(info[base + Int(CPU_STATE_USER)]), sys = UInt64(info[base + Int(CPU_STATE_SYSTEM)])
            let nice = UInt64(info[base + Int(CPU_STATE_NICE)]), idle = UInt64(info[base + Int(CPU_STATE_IDLE)])
            busy += user + sys + nice
            total += user + sys + nice + idle
            perCore.append((user + sys + nice, user + sys + nice + idle))
        }
        if lastCoreTicks.count == perCore.count {
            cores = zip(perCore, lastCoreTicks).map { n, o in
                n.total > o.total ? Double(n.busy - o.busy) / Double(n.total - o.total) * 100 : 0
            }
        }
        lastCoreTicks = perCore
        defer { lastTicks = (busy, total) }
        guard let last = lastTicks, total > last.total else { return 0 }
        return Double(busy - last.busy) / Double(total - last.total) * 100
    }

    // MARK: GPU

    static func gpuUtilization() -> Double {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(iter) }
        var best = 0.0
        while case let e = IOIteratorNext(iter), e != 0 {
            defer { IOObjectRelease(e) }
            guard let p = IORegistryEntryCreateCFProperty(e, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] else { continue }
            let v = (p["Device Utilization %"] as? NSNumber)?.doubleValue ?? (p["GPU Activity(%)"] as? NSNumber)?.doubleValue ?? 0
            best = max(best, v)
        }
        return best
    }

    /// 每个进程累计用掉的 GPU 时间（纳秒），来自 GPU 驱动给每个客户端记的账
    nonisolated static func gpuTimeByPID() -> [pid_t: UInt64] {
        var r: [pid_t: UInt64] = [:]
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS else { return r }
        defer { IOObjectRelease(iter) }
        while case let acc = IOIteratorNext(iter), acc != 0 {
            defer { IOObjectRelease(acc) }
            var kids: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(acc, kIOServicePlane, &kids) == KERN_SUCCESS else { continue }
            while case let c = IOIteratorNext(kids), c != 0 {
                defer { IOObjectRelease(c) }
                guard let creator = IORegistryEntryCreateCFProperty(c, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? String,
                      let usage = IORegistryEntryCreateCFProperty(c, "AppUsage" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? [[String: Any]] else { continue }
                // 形如 "pid 411, WindowServer"
                let digits = creator.dropFirst(4).prefix { $0.isNumber }
                guard let pid = pid_t(digits) else { continue }
                let t = usage.reduce(UInt64(0)) { $0 + ((($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value) ?? 0) }
                r[pid, default: 0] += t
            }
            IOObjectRelease(kids)
        }
        return r
    }

    // MARK: 内存

    /// 与“活动监视器”的“已使用内存”一致：App 内存 + 联动内存 + 被压缩
    static func memory() -> (used: UInt64, pressure: Int, app: UInt64, wired: UInt64, compressed: UInt64, cached: UInt64) {
        var vm = vm_statistics64()
        var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let ok = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) }
        }
        var used: UInt64 = 0, appB: UInt64 = 0, wired: UInt64 = 0, comp: UInt64 = 0, cached: UInt64 = 0
        if ok == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            let app = UInt64(vm.internal_page_count) - UInt64(min(vm.purgeable_count, vm.internal_page_count))
            appB = app * page
            wired = UInt64(vm.wire_count) * page
            comp = UInt64(vm.compressor_page_count) * page
            cached = (UInt64(vm.external_page_count) + UInt64(vm.purgeable_count)) * page
            used = appB + wired + comp
        }
        var level: Int32 = 1
        var sz = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &sz, nil, 0)
        return (used, Int(level), appB, wired, comp, cached)
    }

    // MARK: 电池

    static func battery() -> Battery? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let d = props?.takeRetainedValue() as? [String: Any] else { return nil }
        func i(_ k: String) -> Int64 { (d[k] as? NSNumber)?.int64Value ?? 0 }
        let percent = Int(i("CurrentCapacity"))
        let design = i("DesignCapacity")
        let maxRaw = i("NominalChargeCapacity") > 0 ? i("NominalChargeCapacity") : i("AppleRawMaxCapacity")
        var watts = Double(i("Voltage")) * Double(i("Amperage")) / 1e6   // 放电时电流为负
        if let t = d["PowerTelemetryData"] as? [String: Any], let load = (t["SystemLoad"] as? NSNumber)?.doubleValue, load > 0 {
            watts = load / 1000
        }
        let onPower = (d["ExternalConnected"] as? Bool) ?? false
        let left = i("TimeRemaining")
        return Battery(percent: percent, charging: (d["IsCharging"] as? Bool) ?? false, onPower: onPower,
                       watts: abs(watts), health: design > 0 ? Int(min(100, Double(maxRaw) / Double(design) * 100)) : 0,
                       cycles: Int(i("CycleCount")), minutesLeft: !onPower && left > 0 && left < 6000 ? Int(left) : nil)
    }

    static func swap() -> UInt64 {
        var x = xsw_usage()
        var sz = MemoryLayout<xsw_usage>.size
        return sysctlbyname("vm.swapusage", &x, &sz, nil, 0) == 0 ? x.xsu_used : 0
    }

    // MARK: 网络

    private func netRates() -> (Double, Double) {
        var ib: UInt64 = 0, ob: UInt64 = 0
        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0, let first = ifap {
            var p: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = p {
                let name = String(cString: cur.pointee.ifa_name)
                if cur.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                   name.hasPrefix("en") || name.hasPrefix("pdp_ip"),
                   let d = cur.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) {
                    ib += UInt64(d.pointee.ifi_ibytes); ob += UInt64(d.pointee.ifi_obytes)
                }
                p = cur.pointee.ifa_next
            }
            freeifaddrs(first)
        }
        let t = Date()
        defer { lastNet = (ib, ob, t) }
        guard let l = lastNet, ib >= l.i, ob >= l.o else { return (0, 0) }
        let dt = max(t.timeIntervalSince(l.t), 0.1)
        return (Double(ib - l.i) / dt, Double(ob - l.o) / dt)
    }
}

extension Fmt {
    static func rate(_ b: Double) -> String {
        if b >= 1_048_576 { return String(format: "%.1fM/s", b / 1_048_576) }
        if b >= 1024 { return String(format: "%.0fK/s", b / 1024) }
        return String(format: "%.0fB/s", b)
    }
    /// 紧凑格式：0.9G、360G、512M
    static func short(_ b: Int64, decimal: Bool = false) -> String {
        let g = Double(b) / (decimal ? 1_000_000_000 : 1_073_741_824)
        if g >= 100 { return String(format: "%.0fG", g) }
        if g >= 1 { return String(format: "%.1fG", g) }
        return String(format: "%.0fM", g * 1024)
    }
}
