import CoreWLAN

/// 当前 Wi-Fi 接口的状态（CoreWLAN）。不申请定位权限，所以通常拿不到网络名称。
public enum WiFiInfo {
    /// 没有 Wi-Fi 接口（或读不到接口名）时返回 nil。
    public static func current() -> WiFiStatus? {
        guard let interface = CWWiFiClient.shared().interface(), let name = interface.interfaceName else { return nil }

        let poweredOn = interface.powerOn()
        let mode = interface.activePHYMode()
        let rssi = interface.rssiValue()
        let transmitRate = interface.transmitRate()
        let connected = poweredOn && mode != .modeNone && (rssi != 0 || transmitRate > 0)
        // CoreWLAN 读不到时给 0；0 dBm 不是真实读数，当成没有
        let noise = connected ? nonZero(interface.noiseMeasurement()) : nil
        let measuredRSSI = connected ? nonZero(rssi) : nil
        let channel = connected ? interface.wlanChannel() : nil

        return WiFiStatus(
            interfaceName: name,
            poweredOn: poweredOn,
            connected: connected,
            ssid: interface.ssid(),
            rssi: measuredRSSI,
            noise: noise,
            transmitRateMbps: connected ? positive(transmitRate) : nil,
            channel: channel?.channelNumber,
            band: channel.flatMap { bandName($0.channelBand) },
            channelWidthMHz: channel.flatMap { widthMHz($0.channelWidth) },
            standard: connected ? standardName(mode) : nil,
            signal: measuredRSSI.map { signal(rssi: $0, noise: noise) }
        )
    }

    private static func nonZero(_ value: Int) -> Int? { value == 0 ? nil : value }

    /// 连接速率读不到时 CoreWLAN 给 0，不当成「0 Mbps」显示。
    static func positive(_ rate: Double) -> Double? { rate.isFinite && rate > 0 && rate < 1_000_000 ? rate : nil }

    /// 按 RSSI 和信噪比给信号分级。
    public static func signal(rssi: Int, noise: Int?) -> WiFiSignal {
        // 没有噪声读数时，只比较 RSSI。
        let measuredNoise = noise ?? Int.min
        if rssi >= -55 && measuredNoise <= rssi - 40 { return .excellent }
        if rssi >= -67 && measuredNoise <= rssi - 25 { return .good }
        if rssi >= -75 && measuredNoise <= rssi - 15 { return .fair }
        return .poor
    }

    private static func bandName(_ band: CWChannelBand) -> String? {
        switch band {
        case .band2GHz: return tr("2.4 GHz", "2.4 GHz")
        case .band5GHz: return tr("5 GHz", "5 GHz")
        case .band6GHz: return tr("6 GHz", "6 GHz")
        case .bandUnknown: return nil
        @unknown default: return nil
        }
    }

    private static func widthMHz(_ width: CWChannelWidth) -> Int? {
        switch width {
        case .width20MHz: return 20
        case .width40MHz: return 40
        case .width80MHz: return 80
        case .width160MHz: return 160
        case .widthUnknown: return nil
        @unknown default: return nil
        }
    }

    private static func standardName(_ mode: CWPHYMode) -> String? {
        switch mode {
        case .mode11be: return tr("Wi-Fi 7 (802.11be)", "Wi-Fi 7 (802.11be)")
        case .mode11ax: return tr("Wi-Fi 6 (802.11ax)", "Wi-Fi 6 (802.11ax)")
        case .mode11ac: return tr("Wi-Fi 5 (802.11ac)", "Wi-Fi 5 (802.11ac)")
        case .mode11n: return tr("Wi-Fi 4 (802.11n)", "Wi-Fi 4 (802.11n)")
        case .mode11a: return tr("802.11a", "802.11a")
        case .mode11b: return tr("802.11b", "802.11b")
        case .mode11g: return tr("802.11g", "802.11g")
        case .modeNone: return nil
        @unknown default: return nil
        }
    }
}
