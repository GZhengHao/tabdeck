// 视觉语言：沿用 ArgusLid —— Liquid Glass + 系统绿，等宽小字，选中态用绿色描边而不是整块填色
import SwiftUI

let accent = Color.green
let mono = Font.system(.caption, design: .monospaced)

extension View {
    /// 原生菜单 / 控制中心里的“托盘”：玻璃窗口里的内容用浅色填充，不再叠一层玻璃
    func platter<S: InsettableShape>(_ shape: S, fill: Color = Color.primary.opacity(0.055)) -> some View {
        background(shape.fill(fill))
    }
}

struct SectionTitle: View {
    let text: String
    var trailing: String? = nil
    init(_ t: String, trailing: String? = nil) { text = t; self.trailing = trailing }
    var body: some View {
        HStack {
            Text(text).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Spacer()
            if let trailing { Text(trailing).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal, 4)
    }
}

/// ArgusLid 风格的玻璃小按钮：选中 / 强调时绿色描边 + 淡绿底
struct GlassChip: View {
    let title: String
    var symbol: String? = nil
    var count: Int? = nil
    var tint: Color = accent
    var enabled = true
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .semibold)) }
                    if let count {
                        Text("\(count)").font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .contentTransition(.numericText())
                    }
                }
                .foregroundStyle(enabled ? tint : .secondary)
                Text(title).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(enabled ? (hover ? 0.16 : 0.10) : 0)))
        .glassCard(in: .rect(cornerRadius: 12), interactive: true)
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(enabled ? 0.45 : 0), lineWidth: 1))
        .onHover { hover = $0 }
        .opacity(enabled ? 1 : 0.55)
        .disabled(!enabled)
        .animation(.easeOut(duration: 0.15), value: enabled)
    }
}

/// 窗口 / 应用状态的小图标（比文字徽标安静）
struct StateGlyph: View {
    let state: SwitchItem.State
    var body: some View {
        if let (s, h) = info {
            Image(systemName: s).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary).help(h)
        }
    }
    var info: (String, String)? {
        switch state {
        case .normal: return nil
        case .minimized: return ("arrow.down.right.and.arrow.up.left", "已最小化")
        case .hidden: return ("eye.slash", "已隐藏")
        case .otherSpace: return ("rectangle.on.rectangle", "在其他桌面")
        case .windowless: return ("moon.zzz.fill", "没有窗口，仍在后台运行")
        }
    }
}

/// 绿色小圆点 + 等宽说明文字
struct StatusDot: View {
    let on: Bool
    var body: some View {
        Circle().fill(on ? accent : Color.secondary.opacity(0.5)).frame(width: 6, height: 6)
            .shadow(color: on ? accent.opacity(0.7) : .clear, radius: 3)
    }
}

extension NSImage {
    func then(_ f: (NSImage) -> Void) -> NSImage { f(self); return self }
}

// MARK: - 液态玻璃（对照系统控制中心实测调出来的配方）

extension View {
    /// 液态玻璃模块。跟随系统外观：浅色模式是亮玻璃 + 深色字，深色模式是暗玻璃 + 白字，
    /// 和系统原生窗口一样，任何背景上文字都清楚（之前强制灰玻璃白字，白底上对比度只有约 2:1）。
    /// strong：浮在别的内容上方的提示条，玻璃再实一点
    func liquid<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false, strong: Bool = false) -> some View {
        modifier(LiquidGlass(shape: shape, tint: tint, interactive: interactive, strong: strong))
    }
}

/// 玻璃面板所在窗口四周留出的透明边：玻璃的阴影要能在窗口内完全淡出，
/// 否则会被窗口边缘切出一道硬线
let glassMargin: CGFloat = 36

struct LiquidGlass<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool
    let strong: Bool
    @Environment(\.colorScheme) private var scheme

    /// 整个应用只有这一种玻璃：同样的厚度、同样的底色，不分“强/弱”“可点/不可点”，
    /// 否则不同块的透明度会不一样，看起来很割裂
    private var base: Color { scheme == .dark ? Color.black.opacity(0.55) : Color.white.opacity(0.94) }

    func body(content: Content) -> some View {
        content
            .background(shape.fill(tint ?? .clear))
            // 白色背景上也要看得出边界：一圈细描边 + 柔和阴影，和原生窗口一样
            .overlay(shape.stroke(Color.primary.opacity(scheme == .dark ? 0.18 : 0.10), lineWidth: 0.5))
            .background {
                shape.fill(Color.black.opacity(0.001))
                    .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.14), radius: 10, y: 3)
            }
            .background {
                if #available(macOS 26, *) {
                    // 顺序很重要：玻璃在最下面（提供模糊和边缘高光），统一的底色盖在上面，
                    // 这样玻璃边缘对黑色背景的“压暗”不会因形状不同而深浅不一
                    ZStack {
                        Color.clear.glassEffect(.regular, in: shape)
                        shape.fill(base)
                    }
                } else {
                    shape.fill(base).background(shape.fill(.regularMaterial))
                }
            }
    }
}

/// 液态玻璃的圆形图标按钮（控制中心里那种圆钮）
struct LiquidCircleButton: View {
    let symbol: String
    var size: CGFloat = 34
    var tint: Color? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .liquid(Circle(), tint: tint, interactive: true)
    }
}


// MARK: - 文字用的警示色（系统黄/橙在浅色玻璃上对比度只有约 2:1，看不清）
/// 浅色模式下用加深的版本，深色模式用系统原色
private func adaptive(light: NSColor, dark: NSColor) -> Color {
    Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    })
}
/// 偏高 / 闲置 / 注意
let warnColor = adaptive(light: NSColor(srgbRed: 0.72, green: 0.38, blue: 0.0, alpha: 1), dark: .systemOrange)
/// 很高 / 危险
let dangerColor = adaptive(light: NSColor(srgbRed: 0.80, green: 0.12, blue: 0.10, alpha: 1), dark: .systemRed)
