// 兼容 macOS 14/15：macOS 26 用 Liquid Glass，旧系统退回到系统毛玻璃材质和标准按钮
import SwiftUI

extension View {
    /// 玻璃背景。旧系统用 regularMaterial + 可选色调
    @ViewBuilder
    func glassCard<S: Shape>(in shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26, *) {
            let g: Glass = interactive ? .regular.interactive() : .regular
            self.glassEffect(tint.map { g.tint($0) } ?? g, in: shape)
        } else {
            self.background {
                ZStack {
                    shape.fill(.regularMaterial)
                    if let tint { shape.fill(tint) }
                    shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
            }
        }
    }

    @ViewBuilder
    func glassButton() -> some View {
        if #available(macOS 26, *) { self.buttonStyle(.glass) } else { self.buttonStyle(.bordered) }
    }

    @ViewBuilder
    func glassProminentButton() -> some View {
        if #available(macOS 26, *) { self.buttonStyle(.glassProminent) } else { self.buttonStyle(.borderedProminent) }
    }
}

/// 玻璃容器：macOS 26 让相邻玻璃融合；旧系统直接显示内容
struct GlassContainer<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder var content: Content
    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}
