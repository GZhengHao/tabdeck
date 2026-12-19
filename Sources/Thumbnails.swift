// 窗口缩略图：ScreenCaptureKit（需要“屏幕录制”权限；没有权限时界面退回到图标）
import AppKit
import ScreenCaptureKit

@MainActor
final class Thumbnails: ObservableObject {
    static let shared = Thumbnails()
    @Published private(set) var images: [CGWindowID: NSImage] = [:]
    private var inFlight = Set<CGWindowID>()

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    func refresh(_ ids: [CGWindowID], maxSide: CGFloat = 480) {
        guard Self.hasPermission else { return }
        let wanted = ids.filter { !inFlight.contains($0) }
        guard !wanted.isEmpty else { return }
        wanted.forEach { inFlight.insert($0) }
        Task {
            defer { Task { @MainActor in wanted.forEach { self.inFlight.remove($0) } } }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return }
            let byID = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { a, _ in a })
            let scale = NSScreen.main?.backingScaleFactor ?? 2
            await withTaskGroup(of: (CGWindowID, NSImage?).self) { group in
                for id in wanted {
                    guard let w = byID[id], w.frame.width > 1, w.frame.height > 1 else { continue }
                    group.addTask {
                        let filter = SCContentFilter(desktopIndependentWindow: w)
                        let cfg = SCStreamConfiguration()
                        let k = min(1, maxSide / max(w.frame.width, w.frame.height))
                        cfg.width = max(1, Int(w.frame.width * k * scale))
                        cfg.height = max(1, Int(w.frame.height * k * scale))
                        cfg.showsCursor = false
                        cfg.ignoreShadowsSingleWindow = true
                        guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg),
                              !Thumbnails.isBlank(cg) else {
                            return (id, nil)
                        }
                        return (id, NSImage(cgImage: cg, size: NSSize(width: w.frame.width * k, height: w.frame.height * k)))
                    }
                }
                for await (id, img) in group {
                    if let img { self.images[id] = img }
                }
            }
        }
    }

    /// 其他桌面的窗口有时会截出一张全透明 / 纯色的空图，这种不如显示图标
    nonisolated static func isBlank(_ img: CGImage) -> Bool {
        let n = 16
        var px = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: n, height: n))
        var alpha = 0, minL = 255, maxL = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            alpha += Int(px[i + 3])
            let l = (Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2])) / 3
            minL = min(minL, l); maxL = max(maxL, l)
        }
        return alpha < n * n * 20 || maxL - minL < 6
    }

    func forget(except keep: Set<CGWindowID>) {
        images = images.filter { keep.contains($0.key) }
    }
}
