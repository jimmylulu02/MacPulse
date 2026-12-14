import Foundation
import PulseCore

/// 数字、大小、时间的格式化。全部跟随当前界面语言。
enum Fmt {
    static func bytes(_ value: UInt64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        f.isAdaptive = true
        return f.string(fromByteCount: Int64(clamping: value))
    }

    /// 内存用二进制口径（和「关于本机」、活动监视器一致：24 GB 而不是 25.77 GB）。
    static func memory(_ value: UInt64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .memory
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        f.isAdaptive = true
        return f.string(fromByteCount: Int64(clamping: value))
    }

    static func bytes(_ value: Double) -> String {
        bytes(UInt64(max(0, value)))
    }

    /// 网速、磁盘读写速度。
    static func rate(_ bytesPerSecond: Double) -> String {
        let v = max(0, bytesPerSecond)
        if v < 1024 { return String(format: "%.0f B/s", v) }
        if v < 1024 * 1024 { return String(format: "%.0f KB/s", v / 1024) }
        if v < 1024 * 1024 * 1024 { return String(format: "%.1f MB/s", v / 1024 / 1024) }
        return String(format: "%.2f GB/s", v / 1024 / 1024 / 1024)
    }

    /// 0...1 的比例显示成百分比整数。
    static func percent(_ fraction: Double) -> String {
        // 不是有限数的按 0 显示；上限防止转成整数时溢出
        let value = fraction.isFinite ? min(max(0, fraction), 1_000_000) : 0
        return "\(Int((value * 100).rounded()))%"
    }

    /// 进程 CPU（活动监视器口径，可超过 100）。
    static func cpu(_ percent: Double) -> String {
        String(format: "%.1f%%", max(0, percent))
    }

    static func uptime(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 { return L("\(days) 天 \(hours) 小时", "\(days)d \(hours)h") }
        if hours > 0 { return L("\(hours) 小时 \(minutes) 分钟", "\(hours)h \(minutes)m") }
        return L("\(minutes) 分钟", "\(minutes)m")
    }

    static func minutes(_ value: Int) -> String {
        if value >= 60 { return L("\(value / 60) 小时 \(value % 60) 分钟", "\(value / 60)h \(value % 60)m") }
        return L("\(value) 分钟", "\(value) min")
    }

    static func relative(_ date: Date?) -> String {
        guard let date else { return L("未知", "Unknown") }
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: PulseLanguage.isChinese ? "zh_CN" : "en_US")
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: Date())
    }

    static func date(_ date: Date?) -> String {
        guard let date else { return "—" }
        let f = DateFormatter()
        f.locale = Locale(identifier: PulseLanguage.isChinese ? "zh_CN" : "en_US")
        f.dateStyle = .medium
        f.timeStyle = .none
        return f.string(from: date)
    }

    static func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: PulseLanguage.isChinese ? "zh_CN" : "en_US")
        f.dateStyle = .none
        f.timeStyle = .short
        return f.string(from: date)
    }

    /// 网速：bit/s → "646 Mbps" / "1.25 Gbps"。
    static func bitrate(_ bitsPerSecond: Double) -> String {
        let mbps = bitsPerSecond / 1_000_000
        if mbps >= 1000 { return String(format: "%.2f Gbps", mbps / 1000) }
        if mbps >= 100 { return String(format: "%.0f Mbps", mbps) }
        return String(format: "%.1f Mbps", mbps)
    }

    /// 额度重置时间：一天内说「x 小时 y 分后」，更远说星期几和时间；已经过了说「已重置」。
    static func resetText(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return L("已重置", "Reset") }
        if seconds < 60 { return L("即将重置", "Resets soon") }
        if seconds < 24 * 3600 {
            let total = Int(seconds / 60)
            let h = total / 60, m = total % 60
            if h == 0 { return L("\(m) 分钟后重置", "Resets in \(m) min") }
            if m == 0 { return L("\(h) 小时后重置", "Resets in \(h) h") }
            return L("\(h) 小时 \(m) 分后重置", "Resets in \(h) h \(m) min")
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: PulseLanguage.isChinese ? "zh_CN" : "en_US")
        f.setLocalizedDateFormatFromTemplate("EEEMMMdjmm")
        return L("\(f.string(from: date)) 重置", "Resets \(f.string(from: date))")
    }

    /// 家目录换成 ~，便于阅读。
    static func path(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let p = url.path
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }
}

extension ThermalLevel {
    var label: String {
        switch self {
        case .nominal: return L("正常", "Normal")
        case .fair: return L("略热", "Warm")
        case .serious: return L("过热", "Hot")
        case .critical: return L("严重过热", "Critical")
        }
    }
}

extension MemoryPressure {
    var label: String {
        switch self {
        case .normal: return L("正常", "Normal")
        case .warning: return L("偏高", "Elevated")
        case .critical: return L("严重", "Critical")
        }
    }
}
