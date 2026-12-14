import Foundation
import PulseCore

/// 人工检查「测速时退出」用：只有启动 App 时带着环境变量 MACPULSE_QUIT_DRILL=1 才会打开，平时不起作用。
/// 打开后 App 一启动就开始一次假测速：跑一个不理会退出请求（SIGTERM）的进程，不连网。
/// 然后退出 App，看退出是否在几秒内完成、这个进程有没有被强制结束（进程号写在 $TMPDIR/macpulse-quit-drill.pid）。
enum QuitDrill {
    static let isOn = ProcessInfo.processInfo.environment["MACPULSE_QUIT_DRILL"] == "1"

    static var pidFile: String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("macpulse-quit-drill.pid")
    }

    static let runner: SpeedTestModel.Runner = { _, _ in
        let script = "trap '' TERM; echo $$ > \"$1\"; exec /bin/sleep 60"
        return await SpeedTest.run(executable: "/bin/sh", arguments: ["-c", script, "drill", pidFile], timeout: 90)
    }
}
