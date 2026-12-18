# MacPulse

一个放在菜单栏里的 Mac 小工具：看系统负载、清理空间、管理应用。支持中文和英文，可在设置里切换。

A menu bar utility for macOS: watch system load, free up space and manage apps. Chinese and English, switchable in Settings.

## 功能 / Features

- 实时监控 CPU、内存、磁盘、网络 / Live CPU, memory, disk and network
- 网速测试 / Speed test
- AI 额度：Claude、Codex、Gemini / AI quota for Claude, Codex and Gemini
- 系统垃圾、大文件、空间透镜 / System junk, large files, Space Lens
- 应用卸载、启动项、安全检查、维护 / Uninstaller, startup items, security check, maintenance

## 安装 / Build

需要 macOS 26 或更新，装好 Xcode 命令行工具即可。

Requires macOS 26 or later and the Xcode Command Line Tools.

```bash
scripts/build_app.sh
open build/MacPulse.app
```

## 反馈 / Feedback

在 MacPulse 的「设置 › 反馈」或「帮助」菜单里点一下就能提交，也可以直接到 [Issues](https://github.com/KingJamesGoat23/MacPulse/issues/new/choose)。

Use Settings › Feedback or the Help menu in MacPulse, or open an [issue](https://github.com/KingJamesGoat23/MacPulse/issues/new/choose).

## 许可证 / License

MIT
