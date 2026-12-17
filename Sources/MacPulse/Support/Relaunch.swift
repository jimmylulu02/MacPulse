import AppKit

/// 退出后自动重新打开 MacPulse（像系统设置里给应用换语言后的「重新打开」）。
/// 系统自带的菜单（编辑、显示、窗口、帮助、退出）只在启动时读一次语言，所以换语言后要重新打开才会变。
enum Relaunch {
    /// 等这个进程真的退出了再打开应用；最多等 20 秒，超时就不打开（退出被取消时不会多出一个 MacPulse）。
    static func shellArguments(pid: Int32, appPath: String) -> [String] {
        // 应用路径作为 $0 传进去，不拼进命令里，路径里有空格、引号也没关系
        ["-c", "i=0; while /bin/kill -0 \(pid) 2>/dev/null; do i=$((i+1)); [ $i -gt 100 ] && exit 0; /bin/sleep 0.2; done; /usr/bin/open \"$0\"",
         appPath]
    }

    @MainActor static func now() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = shellArguments(pid: ProcessInfo.processInfo.processIdentifier, appPath: Bundle.main.bundlePath)
        do { try task.run() } catch { return }
        NSApp.terminate(nil)
    }
}
