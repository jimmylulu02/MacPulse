# MacPulse

**English** · [中文](#zh)

A menu bar utility for macOS: watch system load, free up space and manage apps. Chinese and English, switchable in Settings.

## Features

- Live CPU, memory, disk and network
- Speed test
- AI quota for Claude, Codex and Gemini
- System junk, large files, Space Lens
- Uninstaller, startup items, security check, maintenance

## Build

Requires macOS 26 or later and the Xcode Command Line Tools.

```bash
scripts/build_app.sh
open build/MacPulse.app
```

`scripts/build_app.sh --clean-build` also deletes the SwiftPM `.build` folder afterwards.

The menu bar icon is drawn by a small always-running helper (`Agent/MacPulseAgent.m`, AppKit only). The full app (`Contents/MacOS/MacPulseUI`) starts when you click the icon or open MacPulse, and quits about 10 seconds after its windows and panel are closed. It saves what you were looking at and picks it up next time.

## Feedback

Use Settings › Feedback or the Help menu in MacPulse, or open an [issue](https://github.com/jimmylulu02/MacPulse/issues/new/choose).

## License

MIT

---

<a id="zh"></a>

## 中文

[English](#macpulse) · **中文**

一个放在菜单栏里的 Mac 小工具：看系统负载、清理空间、管理应用。支持中文和英文，可在设置里切换。

### 功能

- 实时监控 CPU、内存、磁盘、网络
- 网速测试
- AI 额度：Claude、Codex、Gemini
- 系统垃圾、大文件、空间透镜
- 应用卸载、启动项、安全检查、维护

### 安装

需要 macOS 26 或更新，装好 Xcode 命令行工具即可。

```bash
scripts/build_app.sh
open build/MacPulse.app
```

加 `--clean-build` 会在打包后删掉 SwiftPM 的 `.build` 文件夹。

菜单栏图标由一个常驻的小程序画（`Agent/MacPulseAgent.m`，只用 AppKit）；点图标或打开 MacPulse 时才启动完整的应用（`Contents/MacOS/MacPulseUI`），窗口和面板都关上后约 10 秒自动退出，看到哪里、扫描结果都会留着，下次打开接着用。

### 反馈

在 MacPulse 的「设置 › 反馈」或「帮助」菜单里点一下就能提交，也可以直接到 [Issues](https://github.com/jimmylulu02/MacPulse/issues/new/choose) 提交。

### 许可证

MIT
