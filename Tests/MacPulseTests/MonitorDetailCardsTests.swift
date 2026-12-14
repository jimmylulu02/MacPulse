import Testing
@testable import MacPulse
@testable import PulseCore

/// 主窗口「详细数据」：开机时长、温度状态在两张卡里加起来正好出现一次，有没有电池都一样（Codex 审查第 2 轮）。
@MainActor
@Test(arguments: [true, false])
func uptimeAndThermalAppearExactlyOnce(hasBattery: Bool) {
    var s = SystemMonitor().sample()
    s.battery = hasBattery
        ? BatteryStatus(level: 0.5, isCharging: false, isPluggedIn: false, isFullyCharged: false,
                        cycleCount: 12, designCapacity: nil, fullChargeCapacity: nil, health: 0.9,
                        condition: nil, temperature: nil, timeRemainingMinutes: nil, adapterWatts: nil)
        : nil
    let cards = MonitorDetailCards(s)
    let keys = (cards.systemRows + cards.networkRows).map(\.key)
    #expect(keys.filter { $0 == L("已开机", "Uptime") }.count == 1)
    #expect(keys.filter { $0 == L("温度状态", "Thermal") }.count == 1)
    // 有电池时左边是电池卡、右边是「网络与系统」；没有电池时左边是「系统」、右边只有网络
    #expect(cards.systemRows.contains { $0.key == L("电量", "Charge") } == hasBattery)
    #expect(cards.systemTitle == (hasBattery ? L("电池", "Battery") : L("系统", "System")))
    #expect(cards.networkTitle == (hasBattery ? L("网络与系统", "Network and System") : L("网络", "Network")))
    // 每张卡都至少有一行，行名不重复
    #expect(!cards.systemRows.isEmpty && !cards.networkRows.isEmpty)
    #expect(Set(keys).count == keys.count)
}
