// 设置窗口
import AppKit
import SwiftUI
import ServiceManagement

struct SettingsView: View {
    @ObservedObject var prefs = Prefs.shared
    @ObservedObject var updater = Updater.shared
    @ObservedObject var perms: PermissionState
    var onPauseTap: (Bool) -> Void

    var body: some View {
        TabView {
            general.tabItem { Label("通用", systemImage: "gearshape") }
            switcher.tabItem { Label("切换器", systemImage: "rectangle.stack") }
            cleanup.tabItem { Label("后台清理", systemImage: "xmark.bin") }
            appLists.tabItem { Label("应用名单", systemImage: "list.bullet") }
        }
        .frame(width: 560, height: 520)
    }

    // MARK: 通用

    private var general: some View {
        Form {
            Section("权限") {
                permRow("辅助功能", ok: perms.accessibility,
                        why: "拦截快捷键、读取和操作窗口，必须开启",
                        action: { Permissions.requestAccessibility() })
                permRow("屏幕录制", ok: perms.screen,
                        why: "显示窗口缩略图；不开启则显示应用图标",
                        action: { Permissions.requestScreen() })
            }
            Section("快捷键") {
                LabeledContent("窗口切换") {
                    HotkeyField(hotkey: $prefs.switcherHotkey, onPause: onPauseTap)
                }
                LabeledContent("后台管理") {
                    HotkeyField(hotkey: $prefs.managerHotkey, onPause: onPauseTap)
                }
                Text("切换器快捷键设为 ⌘Tab 时，TabDeck 会接管系统的 ⌘Tab；退出 TabDeck 后自动还原。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("恢复为 ⌘Tab") { prefs.switcherHotkey = .commandTab }
                    Button("改用 ⌥Tab（保留系统 ⌘Tab）") { prefs.switcherHotkey = .optionTab }
                }
            }
            Section {
                Toggle("菜单栏显示运行中的应用数量", isOn: $prefs.menuBarCount)
                LoginToggle()
            }
            Section("更新") {
                Toggle("自动检查更新", isOn: $updater.autoCheck)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前版本 \(updater.currentVersion)")
                        if let t = updateStatus { Text(t).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if updater.isBusy { ProgressView().controlSize(.small) }
                    if case .failed = updater.state { Button("打开发布页") { NSWorkspace.shared.open(Updater.releasePage) } }
                    if updater.latestVersion != nil {
                        Button("更新并重启") { Task { await updater.installLatest() } }
                            .buttonStyle(.borderedProminent).disabled(updater.isBusy)
                    } else {
                        Button("检查更新") { Task { await updater.check(userInitiated: true) } }.disabled(updater.isBusy)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var updateStatus: String? {
        switch updater.state {
        case .checking: return "正在检查…"
        case .downloading: return "正在下载…"
        case .installing: return "正在安装，马上重启…"
        case .upToDate: return "已是最新版本"
        case .failed(let m): return m
        case .idle: return updater.latestVersion.map { "新版本 \($0) 可用" }
        }
    }

    private func permRow(_ name: String, ok: Bool, why: String, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .yellow)
            VStack(alignment: .leading) {
                Text(name)
                Text(why).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !ok { Button("去开启", action: action) }
        }
    }

    // MARK: 切换器

    private var switcher: some View {
        Form {
            Section("显示") {
                Picker("列表内容", selection: $prefs.mode) {
                    ForEach(SwitchMode.allCases) { Text($0.title).tag($0) }
                }
                Picker("卡片样式", selection: $prefs.cardStyle) {
                    ForEach(CardStyle.allCases) { Text($0.title).tag($0) }
                }
                Toggle("显示没有窗口的应用（容易忘记关的那些）", isOn: $prefs.showWindowless)
                Toggle("显示最小化 / 隐藏的窗口", isOn: $prefs.showMinimized)
                Toggle("只显示鼠标所在屏幕的窗口", isOn: $prefs.onlyCurrentScreen)
                LabeledContent("面板出现延迟") {
                    HStack {
                        Slider(value: $prefs.showDelay, in: 0...0.4, step: 0.02).frame(width: 180)
                        Text("\(Int(prefs.showDelay * 1000)) ms").monospacedDigit().frame(width: 56, alignment: .trailing)
                    }
                }
                Text("快速按一下就松开时直接切回上一个窗口，不闪面板。").font(.caption).foregroundStyle(.secondary)
            }
            Section("按住修饰键时") {
                shortcut("Tab / ⇧Tab，方向键", "选择")
                shortcut("`", "只在同一应用的窗口之间切换")
                shortcut("Q", "退出应用")
                shortcut("W", "关闭窗口")
                shortcut("M / H / F", "最小化 / 隐藏 / 全屏")
                shortcut("P", "加入/移出保护名单")
                shortcut("Esc", "取消")
                shortcut("在卡片上两指上滑", "退出应用（像 iPhone 那样）")
            }
        }
        .formStyle(.grouped)
    }

    private func shortcut(_ k: String, _ v: String) -> some View {
        LabeledContent(k) { Text(v).foregroundStyle(.secondary) }
    }

    // MARK: 后台清理

    private var cleanup: some View {
        Form {
            Section {
                AppListEditor(ids: $prefs.quitOnClose)
            } header: {
                Text("关掉最后一个窗口时自动退出")
            } footer: {
                Text("Mac 上点红色关闭按钮只是关窗口，应用还在后台跑。加到这里的应用，窗口全关掉就会直接退出（类似 Windows）。适合预览、文本编辑、各种设置类工具。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("保护") {
                Toggle("受保护的应用需要连按两次 ⌘Q 才会退出", isOn: $prefs.doubleQProtected)
                Toggle("内存压力偏高时提醒，并告诉我是谁占得最多", isOn: $prefs.pressureAlert)
            }
            Section("闲置提醒") {
                Picker("应用闲置超过", selection: $prefs.idleHours) {
                    Text("关闭").tag(0.0)
                    Text("30 分钟").tag(0.5)
                    Text("1 小时").tag(1.0)
                    Text("2 小时").tag(2.0)
                    Text("4 小时").tag(4.0)
                    Text("8 小时").tag(8.0)
                }
                Toggle("发送通知提醒", isOn: $prefs.idleNotify).disabled(prefs.idleHours == 0)
                Toggle("自动退出闲置且没有窗口的应用", isOn: $prefs.autoQuitIdleWindowless).disabled(prefs.idleHours == 0)
                Text("“闲置”是指从你最后一次切到它开始计算。受保护的应用和当前前台应用永远不会被提醒或退出。退出是正常退出，有未保存内容的应用会照常询问；退出的应用可以在后台管理面板底部一键重新打开。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 名单

    private var appLists: some View {
        Form {
            Section {
                AppListEditor(ids: $prefs.protected)
            } header: {
                Text("保护名单")
            } footer: {
                Text("一键清理、闲置提醒、自动退出都会跳过这些应用。").font(.caption).foregroundStyle(.secondary)
            }
            Section {
                AppListEditor(ids: $prefs.excluded)
            } header: {
                Text("不在切换器中显示")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 应用列表编辑

struct AppListEditor: View {
    @Binding var ids: [String]

    var body: some View {
        ForEach(ids, id: \.self) { id in
            HStack {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 18, height: 18)
                    Text(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
                } else {
                    Text(id)
                }
                Spacer()
                Button { ids.removeAll { $0 == id } } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
            }
        }
        Menu("添加应用…") {
            ForEach(Activity.userApps().filter { !ids.contains($0.bundleIdentifier ?? "") }, id: \.processIdentifier) { a in
                Button(a.localizedName ?? "?") { if let b = a.bundleIdentifier { ids.append(b) } }
            }
            Divider()
            Button("从“应用程序”文件夹选择…") {
                let p = NSOpenPanel()
                p.allowedContentTypes = [.application]
                p.directoryURL = URL(fileURLWithPath: "/Applications")
                p.allowsMultipleSelection = true
                if p.runModal() == .OK {
                    for u in p.urls { if let b = Bundle(url: u)?.bundleIdentifier, !ids.contains(b) { ids.append(b) } }
                }
            }
        }
        .fixedSize()
    }
}

// MARK: - 开机启动

struct LoginToggle: View {
    @State private var on = SMAppService.mainApp.status == .enabled
    @State private var error: String?
    var body: some View {
        Toggle("登录时自动启动", isOn: Binding(get: { on }, set: { v in
            do {
                if v { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                on = v; error = nil
            } catch {
                self.error = "设置失败：\(error.localizedDescription)（请先把 TabDeck 放进“应用程序”文件夹）"
            }
        }))
        if let error { Text(error).font(.caption).foregroundStyle(.red) }
    }
}

// MARK: - 快捷键录制

struct HotkeyField: View {
    @Binding var hotkey: Hotkey
    var onPause: (Bool) -> Void
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        Button {
            recording ? stop() : start()
        } label: {
            Text(recording ? "请按下新的快捷键…" : hotkey.display)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .frame(minWidth: 140)
        }
        .tint(recording ? .green : nil)
    }

    private func start() {
        recording = true
        onPause(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 && Hotkey.mods(from: e.modifierFlags) == 0 { stop(); return nil } // 单按 Esc 取消
            let m = Hotkey.mods(from: e.modifierFlags)
            guard m & ~Hotkey.shift != 0 else { NSSound.beep(); return nil }   // 至少要有 ⌘ ⌥ ⌃ 之一
            hotkey = Hotkey(keyCode: e.keyCode, mods: m, keyName: Hotkey.name(for: e))
            stop()
            return nil
        }
    }

    private func stop() {
        recording = false
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        onPause(false)
    }
}
