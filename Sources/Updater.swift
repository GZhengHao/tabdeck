// 检查更新：从 GitHub Releases 查新版本；用户点“更新”后 下载 → 校验 SHA-256 → 替换 → 重启
// 只会自动检查，不会自动安装。用 URLSession 下载的文件不带隔离标记，更新后打开不会被 Gatekeeper 拦截。
import AppKit
import CryptoKit

struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ m: String) { errorDescription = m }
}

@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()
    static let repo = "GZhengHao/tabdeck"
    static let assetName = "TabDeck.zip"
    static let releasePage = URL(string: "https://github.com/\(repo)/releases/latest")!

    enum State: Equatable {
        case idle, checking, upToDate, downloading, installing
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var latestVersion: String?       // 仅当比当前版本新时非 nil
    @Published var autoCheck: Bool {
        didSet {
            UserDefaults.standard.set(autoCheck, forKey: "autoUpdateCheck")
            if autoCheck && !oldValue { checkInBackground() }
        }
    }

    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    private var timer: Timer?

    private init() {
        autoCheck = UserDefaults.standard.object(forKey: "autoUpdateCheck") as? Bool ?? true
    }

    /// 启动 10 秒后检查一次，之后每 12 小时一次
    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkInBackground() }
        timer = Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkInBackground() }
        }
    }

    var isBusy: Bool { state == .checking || state == .downloading || state == .installing }

    private func checkInBackground() {
        guard autoCheck, !isBusy else { return }
        Task { await check(userInitiated: false) }
    }

    // MARK: 检查

    func check(userInitiated: Bool) async {
        guard !isBusy else { return }
        state = .checking
        do {
            var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("TabDeck-Updater", forHTTPHeaderField: "User-Agent")
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.timeoutInterval = 20
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String else { throw UpdateError("读不到版本信息，请稍后再试") }
            let v = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            // 版本号会拼进下载地址，只接受 1.2.3 这种格式
            guard v.range(of: #"^\d+(\.\d+)*$"#, options: .regularExpression) != nil else { throw UpdateError("版本号格式不对") }
            latestVersion = Self.isNewer(v, than: currentVersion) ? v : nil
            state = latestVersion == nil && userInitiated ? .upToDate : .idle
        } catch {
            state = userInitiated ? .failed("检查失败：\(error.localizedDescription)") : .idle   // 自动检查失败不打扰
        }
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    // MARK: 安装

    func installLatest() async {
        guard let v = latestVersion, !isBusy else { return }
        let dest = Bundle.main.bundleURL
        let parent = dest.deletingLastPathComponent().path
        guard FileManager.default.isWritableFile(atPath: parent), FileManager.default.isWritableFile(atPath: dest.path) else {
            state = .failed("没有权限替换当前位置的 TabDeck，请到发布页手动下载")
            return
        }
        state = .downloading
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("TabDeck-update-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let base = "https://github.com/\(Self.repo)/releases/download/v\(v)/"
            let sum = try await Self.fetch(base + Self.assetName + ".sha256")
            let zip = try await Self.fetch(base + Self.assetName)
            let expected = String(decoding: sum, as: UTF8.self).split(separator: " ").first.map { $0.lowercased() } ?? ""
            let actual = SHA256.hash(data: zip).map { String(format: "%02x", $0) }.joined()
            guard expected == actual else { throw UpdateError("文件校验不一致，已取消更新") }

            state = .installing
            let zipURL = work.appendingPathComponent(Self.assetName)
            try zip.write(to: zipURL)
            let newApp = work.appendingPathComponent("TabDeck.app")
            let unzipped = await Self.run("/usr/bin/ditto", ["-x", "-k", zipURL.path, work.path])
            let intact = await Self.run("/usr/bin/codesign", ["--verify", "--strict", newApp.path])
            guard unzipped, intact,
                  let info = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist")),
                  info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
                  info["CFBundleShortVersionString"] as? String == v else {
                throw UpdateError("安装包内容不对，已取消更新")
            }
            let script = work.appendingPathComponent("swap.sh")
            try Self.swapScript.write(to: script, atomically: true, encoding: .utf8)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [script.path, "\(getpid())", newApp.path, dest.path, work.path]
            try p.run()
            NSApp.terminate(nil)        // 正常退出会先恢复系统 ⌘Tab，新版启动后再接管
        } catch {
            try? FileManager.default.removeItem(at: work)
            state = .failed("更新失败：\(error.localizedDescription)")
        }
    }

    /// 等旧版退出 → 新版先完整复制到旁边 → 再换名。任何一步失败都保留 / 换回旧版
    private static let swapScript = """
    #!/bin/bash
    PID="$1"; NEW="$2"; DEST="$3"; WORK="$4"
    for i in $(seq 1 100); do kill -0 "$PID" 2>/dev/null || break; sleep 0.2; done
    kill -0 "$PID" 2>/dev/null && { rm -rf "$WORK"; exit 1; }
    NEXT="$DEST.new-$PID"; OLD="$DEST.old-$PID"
    if /usr/bin/ditto "$NEW" "$NEXT" && mv "$DEST" "$OLD"; then
      if mv "$NEXT" "$DEST"; then rm -rf "$OLD"; else mv "$OLD" "$DEST"; fi
    fi
    rm -rf "$NEXT"
    /usr/bin/open "$DEST"
    rm -rf "$WORK"
    """

    private static func fetch(_ url: String) async throws -> Data {
        let (d, r) = try await URLSession.shared.data(from: URL(string: url)!)
        guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("下载失败，请稍后再试") }
        return d
    }

    private nonisolated static func run(_ path: String, _ args: [String]) async -> Bool {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path); p.arguments = args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }.value
    }
}
