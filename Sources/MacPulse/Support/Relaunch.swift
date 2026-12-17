import AppKit

/// 退出后自动重新打开 MacPulse（像系统设置里给应用换语言后的「重新打开」）。
/// 系统自带的菜单（编辑、显示、窗口、帮助、退出）只在启动时读一次语言，所以换语言后要重新打开才会变。
enum Relaunch {
    /// 点了「重新打开」、正在退出。真正确定退出时（applicationWillTerminate）才去启动重新打开的脚本，
    /// 所以连点、或退出被拦下都不会多开一个，也不会在之后把 MacPulse 又拉起来。
    @MainActor private(set) static var requested = false

    /// 只有作为 .app 运行时才能重新打开（swift run 之类没有应用包，open 只会打开一个文件夹）。
    static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// 等这个进程真的退出了再打开应用；最多等 20 秒，超时就不打开。
    static func shellArguments(pid: Int32, appPath: String) -> [String] {
        // 应用路径作为 $1 传进去，不拼进命令里，路径里有空格、引号也没关系
        ["-c", "i=0; while /bin/kill -0 \(pid) 2>/dev/null; do i=$((i+1)); [ $i -gt 100 ] && exit 0; /bin/sleep 0.2; done; /usr/bin/open \"$1\"",
         "macpulse-relaunch", appPath]
    }

    @MainActor static func now() {
        guard isAvailable, !requested else { return }
        requested = true
        NSApp.terminate(nil)
    }

    /// 由 applicationWillTerminate 调用：这时已经确定要退出。
    @MainActor static func launchHelperIfRequested() {
        guard requested else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = shellArguments(pid: ProcessInfo.processInfo.processIdentifier, appPath: Bundle.main.bundlePath)
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
    }
}
