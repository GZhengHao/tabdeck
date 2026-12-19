// 菜单栏顶部的系统概览：CPU / GPU / 内存 三块小卡片（带最近 2 分钟曲线），下面一行网络、交换、磁盘
import SwiftUI

struct SystemOverview: View {
    @ObservedObject var sys: SystemStats
    var apps: [BgApp]
    var onSort: (BgSort) -> Void
    @State private var open: Kind?
    enum Kind { case cpu, gpu, mem }

    var body: some View {
        let n = sys.now
        VStack(spacing: MenuPanel.gap) {
            HStack(spacing: MenuPanel.gap) {
                Tile(title: "CPU · \(n.cores.count) 核", value: String(format: "%.0f%%", n.cpu),
                     history: sys.cpuHistory, color: color(n.cpu, 60, 85), selected: open == .cpu)
                    .onTapGesture { toggle(.cpu, .cpu) }
                    .help("所有核心的平均占用。点开看每个核心和最耗 CPU 的应用")
                Tile(title: "GPU", value: String(format: "%.0f%%", n.gpu),
                     history: sys.gpuHistory, color: color(n.gpu, 60, 85), selected: open == .gpu)
                    .onTapGesture { toggle(.gpu, .gpu) }
                    .help("GPU 占用。点开看哪些应用在用 GPU")
                Tile(title: "内存 · \(pressureText(n.pressure))",
                     value: String(format: "%.1f/%.0fG", Double(n.memUsed) / 1_073_741_824, Double(n.memTotal) / 1_073_741_824),
                     history: sys.memHistory, color: memColor(n), selected: open == .mem)
                    .onTapGesture { toggle(.mem, .memory) }
                    .help("已使用内存（与“活动监视器”一致）和内存压力。点开看内存构成")
            }
            if let open {
                detail(open, n)
                    .liquid(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
            HStack(spacing: 8) {
                Label(Fmt.rate(n.netIn), systemImage: "arrow.down")
                Label(Fmt.rate(n.netOut), systemImage: "arrow.up")
                Spacer(minLength: 4)
                if let b = n.battery { battery(b) }
                Text("磁盘剩 \(Fmt.short(n.diskFree, decimal: true))")
                    .foregroundStyle(n.diskTotal > 0 && Double(n.diskFree) / Double(n.diskTotal) < 0.1 ? warnColor : .secondary)
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)
            .labelStyle(TightLabel())
            .lineLimit(1)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .liquid(Capsule())
        }
    }

    private func toggle(_ k: Kind, _ sort: BgSort) {
        withAnimation(.snappy) { open = open == k ? nil : k }
        onSort(sort)
    }

    // MARK: 详情

    @ViewBuilder
    private func detail(_ k: Kind, _ n: SysSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch k {
            case .cpu:
                CoreBars(values: n.cores)
                    .frame(height: 30)
                topList(apps.sorted { $0.stats.cpu > $1.stats.cpu }.prefix(3).filter { $0.stats.cpu >= 1 },
                        value: { String(format: "%.0f%%", $0.stats.cpu) }, empty: "没有应用在大量使用 CPU")
            case .gpu:
                topList(apps.sorted { $0.stats.gpu > $1.stats.gpu }.prefix(3).filter { $0.stats.gpu >= 1 },
                        value: { String(format: "%.0f%%", $0.stats.gpu) },
                        empty: "应用都没怎么用 GPU，占用主要来自系统界面绘制（WindowServer）")
            case .mem:
                MemoryBar(n: n)
                HStack(spacing: 10) {
                    legend("App", n.memApp, accent)
                    legend("联动", n.memWired, .blue)
                    legend("压缩", n.memCompressed, .purple)
                    legend("缓存", n.memCached, .secondary)
                }
                if n.swapUsed > 0 {
                    Text("交换 \(Fmt.short(Int64(n.swapUsed)))\(n.swapUsed > 2 << 30 ? "，内存不太够用了，清掉几个大应用最有效" : "")")
                        .font(.system(size: 10)).foregroundStyle(n.swapUsed > 2 << 30 ? warnColor : .secondary)
                }
                topList(apps.sorted { $0.stats.memory > $1.stats.memory }.prefix(3).map { $0 },
                        value: { Fmt.bytes($0.stats.memory) }, empty: "")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func topList(_ list: [BgApp], value: @escaping (BgApp) -> String, empty: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if list.isEmpty && !empty.isEmpty {
                Text(empty).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            ForEach(list) { a in
                HStack(spacing: 6) {
                    Image(nsImage: a.icon).resizable().frame(width: 14, height: 14)
                    Text(a.name).font(.system(size: 11)).lineLimit(1)
                    Spacer()
                    Text(value(a)).font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func legend(_ t: String, _ v: UInt64, _ c: Color) -> some View {
        HStack(spacing: 3) {
            Circle().fill(c).frame(width: 5, height: 5)
            Text("\(t) \(Fmt.short(Int64(v)))")
        }
        .font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).fixedSize()
    }

    private func battery(_ b: Battery) -> some View {
        let icon = b.charging ? "battery.100percent.bolt" : (b.onPower ? "powerplug" :
            ["battery.0percent", "battery.25percent", "battery.50percent", "battery.75percent", "battery.100percent"][min(4, max(0, (b.percent + 12) / 25))])
        var help = "电量 \(b.percent)% · 整机功耗 \(String(format: "%.1f", b.watts)) W · 电池健康 \(b.health)% · 循环 \(b.cycles) 次"
        if let m = b.minutesLeft { help += " · 预计还能用 \(m / 60) 小时 \(m % 60) 分" }
        return HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 10))
            Text("\(b.percent)% \(String(format: "%.1fW", b.watts))")
        }
        .foregroundStyle(!b.onPower && b.percent <= 20 ? dangerColor : .secondary)
        .help(help)
    }

    private func memColor(_ n: SysSnapshot) -> Color { n.pressure >= 4 ? dangerColor : (n.pressure >= 2 ? warnColor : accent) }

    private func color(_ v: Double, _ warn: Double, _ bad: Double) -> Color {
        v >= bad ? dangerColor : (v >= warn ? warnColor : accent)
    }

    private func pressureText(_ p: Int) -> String {
        p >= 4 ? "紧张" : (p >= 2 ? "偏高" : "正常")
    }
}

/// 每个核心一根竖条
private struct CoreBars: View {
    let values: [Double]
    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(values.enumerated()), id: \.offset) { _, v in
                GeometryReader { g in
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(v >= 85 ? dangerColor : (v >= 60 ? warnColor : accent))
                            .frame(height: max(2, g.size.height * CGFloat(min(v, 100)) / 100))
                    }
                }
                .background(RoundedRectangle(cornerRadius: 1.5).fill(Color.primary.opacity(0.07)))
            }
        }
        .animation(.easeOut(duration: 0.3), value: values)
    }
}

/// 内存构成横条：App / 联动 / 压缩 / 缓存 / 空闲
private struct MemoryBar: View {
    let n: SysSnapshot
    var body: some View {
        GeometryReader { g in
            let total = Double(max(n.memTotal, 1))
            let parts: [(UInt64, Color)] = [(n.memApp, accent), (n.memWired, .blue), (n.memCompressed, .purple), (n.memCached, Color.secondary.opacity(0.5))]
            HStack(spacing: 1) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, p in
                    Rectangle().fill(p.1).frame(width: max(0, g.size.width * CGFloat(Double(p.0) / total)))
                }
                Spacer(minLength: 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .background(RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.07)))
        }
        .frame(height: 8)
    }
}

private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 2) { configuration.icon.font(.system(size: 8, weight: .bold)); configuration.title }
    }
}

private struct Tile: View {
    let title: String
    let value: String
    let history: [Double]
    let color: Color
    var selected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
                .lineLimit(1).minimumScaleFactor(0.7)
            Sparkline(values: history, color: color).frame(height: 18)
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .liquid(RoundedRectangle(cornerRadius: 20, style: .continuous), tint: selected ? color.opacity(0.22) : nil, interactive: true)
        .animation(.easeOut(duration: 0.3), value: value)
    }
}

/// 迷你曲线：0–100 固定刻度，最新的在右边
struct Sparkline: View {
    let values: [Double]
    let color: Color

    var body: some View {
        GeometryReader { g in
            let pts = points(in: g.size)
            ZStack {
                if pts.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: pts[0].x, y: g.size.height))
                        pts.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: pts.last!.x, y: g.size.height))
                        p.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [color.opacity(0.35), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    Path { p in p.addLines(pts) }
                        .stroke(color, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                        .shadow(color: color.opacity(0.6), radius: 2)
                }
            }
        }
    }

    private func points(in s: CGSize) -> [CGPoint] {
        let n = SystemStats.historyLen
        let v = values.suffix(n)
        let step = s.width / CGFloat(max(n - 1, 1))
        let start = CGFloat(n - v.count) * step
        return v.enumerated().map { i, x in
            CGPoint(x: start + CGFloat(i) * step, y: s.height - CGFloat(min(max(x, 0), 100) / 100) * (s.height - 1.5) - 0.75)
        }
    }
}
