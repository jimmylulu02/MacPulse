import Foundation

/// 当前 Wi-Fi 接口的状态（CoreWLAN）。不申请定位权限，所以通常拿不到网络名称。
public enum WiFiInfo {
    /// 没有 Wi-Fi 接口时返回 nil。
    public static func current() -> WiFiStatus? { nil }   // 待实现

    /// 按 RSSI 和信噪比给信号分级。
    public static func signal(rssi: Int, noise: Int?) -> WiFiSignal { .fair }   // 待实现
}
