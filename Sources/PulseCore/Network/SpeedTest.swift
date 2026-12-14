import Foundation

/// 用系统自带的 /usr/bin/networkQuality 测网速（苹果的测速服务器）。
public enum SpeedTest {
    /// 跑一次测速，最长约 maxSeconds 秒。任务被取消时结束测速进程并返回 .cancelled。
    public static func run(maxSeconds: Int = 15) async -> Result<SpeedTestResult, SpeedTestError> {
        .failure(.unavailable)   // 待实现
    }

    /// 解析 `networkQuality -c` 的 JSON 输出。
    public static func parse(json: Data, date: Date) -> SpeedTestResult? { nil }
}
