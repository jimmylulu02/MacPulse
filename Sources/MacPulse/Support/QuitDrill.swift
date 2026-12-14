import Foundation
import PulseCore

/// 人工检查「测速时退出」用，只编进调试版（swift build 不带 -c release）；正式版里只剩两个什么都不做的函数。
/// 调试版启动时带着环境变量 MACPULSE_QUIT_DRILL=1，App 一启动就开始一次假测速：
/// 跑一个不理会退出请求（SIGTERM）的进程，不连网、不写任何文件。
/// 然后退出 App，看退出是否在几秒内完成、App 的这个子进程有没有被强制结束（用 pgrep -P 找它）。
enum QuitDrill {
    #if DEBUG
    static let isOn = ProcessInfo.processInfo.environment["MACPULSE_QUIT_DRILL"] == "1"

    @MainActor static func makeSpeedModel() -> SpeedTestModel {
        guard isOn else { return SpeedTestModel() }
        return SpeedTestModel(runner: { _, _ in
            await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", "trap '' TERM; exec /bin/sleep 60"], timeout: 90)
        })
    }

    @MainActor static func startIfOn(_ speed: SpeedTestModel) {
        if isOn { speed.start() }
    }
    #else
    @MainActor static func makeSpeedModel() -> SpeedTestModel { SpeedTestModel() }
    @MainActor static func startIfOn(_ speed: SpeedTestModel) {}
    #endif
}
