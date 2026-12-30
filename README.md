# TabDeck

macOS 的 ⌘Tab 升级版：**按窗口切换**（类似 AltTab），外加 **iOS / Android 式的后台应用管理**，专治“忘了哪些应用还开着”。

A better ⌘Tab for macOS: switch between **windows** (AltTab-style), plus an **iPhone-style background app manager** for the apps you forgot were still running. Menu bar app, macOS 14+, Apple Silicon and Intel; Liquid Glass look on macOS 26.

官网 / Website: https://gzhenghao.github.io/tabdeck/

## 安装 / Install

```bash
curl -fsSL https://raw.githubusercontent.com/GZhengHao/tabdeck/main/install.sh | bash
```

也可以在 [Releases](https://github.com/GZhengHao/tabdeck/releases) 下载 DMG，拖进「应用程序」。App 还没有经过 Apple 公证，用 DMG 安装时第一次打开会被拦，到「系统设置 → 隐私与安全性」点「仍要打开」即可；上面的一键安装没有这个问题。

首次启动需要在「系统设置 → 隐私与安全性」中开启：
- **辅助功能**（必须）：拦截快捷键、读取和操作窗口
- **屏幕录制**（可选）：窗口缩略图和其他桌面窗口的标题；不开则显示图标

## 功能

**窗口切换器（默认 ⌘Tab，可自定义）**
- 按住 ⌘ 连按 Tab 选择、松开切换；快速按一下直接回到上一个窗口，不闪面板
- 每个窗口一张卡片，带实时缩略图，宽度跟着窗口比例走；最小化、隐藏、其他桌面的窗口都在，且有标记
- **没有窗口但仍在运行的应用**也会显示（标“无窗口”）：这类应用最容易忘
- 按住修饰键时：`Q` 退出应用 · `W` 关窗口 · `M` 最小化 · `H` 隐藏 · `F` 全屏 · `` ` `` 只在同应用窗口间切换 · `P` 保护 · `Esc` 取消
- 鼠标悬停选择、点击切换；**在卡片上两指上滑 = 退出应用**（和 iPhone 一样）

**菜单栏面板**
- 所有运行中的应用直接列出来：内存、CPU、GPU、多久没用了
- **右滑退出，左滑保护**；单击切换过去，右键更多操作
- 一键清理：无窗口的应用 / 闲置超过 N 小时的应用 / 全部（保留当前和受保护的应用），清理后可撤销，“最近退出”可单独重开
- 系统概览：CPU、GPU、内存压力实时曲线，点开看每个核心、占用最高的应用、内存构成；网络、电池（功率、健康度）、磁盘剩余

**后台总览（默认 ⌘⇧Esc）**
- 大屏幕看所有应用：缩略图、内存（含 Helper 进程）、CPU、GPU、闲置时间、窗口数
- 上滑卡片 / 点 ✕ / 按 ↑ 或 ⌫ 退出；⌘Z 撤销

**其他**
- 关掉最后一个窗口时自动退出（按应用设置）
- 受保护的应用要连按两次 ⌘Q 才会退出，防止误关
- 内存压力过高时提醒，并告诉你是谁占得最多
- 闲置提醒，可选自动退出“闲置且没有窗口”的应用
- 保护名单、排除名单，登录时自动启动
- 检查更新：有新版本时在菜单栏面板提示，点一下就更新并重启（设置里可关闭自动检查）

## 自己编译 / Build from source

只需要 Xcode Command Line Tools：

```bash
./build.sh            # → build/TabDeck.app（Universal）
./build.sh install    # 编译并安装到 /Applications，然后启动
./build.sh release    # 另外打包 dist/ 下的 DMG 和 zip
FAST=1 ./build.sh     # 只编译本机架构，开发时更快
```

签名使用固定的指定要求，重新编译后权限不会失效。

## 说明
- 快捷键为 ⌘Tab 时会暂时关闭系统自带的 ⌘Tab，TabDeck 退出时自动恢复。如果 TabDeck 被强制结束导致系统 ⌘Tab 失灵，重新打开 TabDeck 再正常退出即可。
- “退出”是正常退出，有未保存内容的应用会照常询问；“强制退出”不会。
- 用到了几个 AltTab 等工具同样在用的私有接口（运行时查找，找不到会退回公开 API）。

## License

MIT
