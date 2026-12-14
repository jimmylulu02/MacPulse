import Darwin
import Foundation
import IOKit
import IOKit.ps

enum MonitorHardware {
    private static let volumeKeys: Set<URLResourceKey> = [
        .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        .volumeIsInternalKey, .volumeIsRemovableKey
    ]

    static func volumes() -> [DiskVolume] {
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        var volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(volumeKeys.union([.volumeAvailableCapacityForImportantUsageKey])),
            options: .skipHiddenVolumes
        ) ?? []
        if !volumes.contains(where: { $0.path == "/" }) { volumes.append(root) }

        return volumes.compactMap { url in
            let path = url.path
            guard path != "/System/Volumes", !path.hasPrefix("/System/Volumes/"),
                  let values = try? url.resourceValues(forKeys: volumeKeys),
                  let capacity = values.volumeTotalCapacity, capacity > 0 else { return nil }

            var status = statfs()
            let hasFileSystemStats = statfs(path, &status) == 0
            let fileSystem = hasFileSystemStats
                ? withUnsafeBytes(of: status.f_fstypename) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                }
                : ""
            let important = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
            // Foundation can report zero for important usage while the filesystem still reports free space.
            let available: UInt64
            if let important, important > 0 {
                available = UInt64(important)
            } else if let standard = values.volumeAvailableCapacity, standard > 0 {
                available = UInt64(standard)
            } else if hasFileSystemStats {
                available = UInt64(status.f_bavail) * UInt64(status.f_bsize)
            } else {
                available = 0
            }
            return DiskVolume(name: values.volumeName ?? path, mountPoint: path, total: UInt64(capacity),
                              available: min(UInt64(capacity), available),
                              isInternal: values.volumeIsInternal ?? false,
                              isRemovable: values.volumeIsRemovable ?? false, fileSystem: fileSystem)
        }.sorted { left, right in
            if (left.mountPoint == "/") != (right.mountPoint == "/") { return left.mountPoint == "/" }
            return left.mountPoint.localizedStandardCompare(right.mountPoint) == .orderedAscending
        }
    }

    static func diskCounters() -> IOCounters? {
        var total: IOCounters?
        forEachService("IOBlockStorageDriver") { service in
            guard let stats = property("Statistics", of: service) as? [String: Any],
                  let read = stats["Bytes (Read)"] as? NSNumber,
                  let written = stats["Bytes (Write)"] as? NSNumber else { return }
            total = (total ?? IOCounters()) + IOCounters(incoming: read.uint64Value, outgoing: written.uint64Value)
        }
        return total
    }

    static func gpu() -> GPUUsage {
        var usage = GPUUsage(utilization: nil, name: nil)
        forEachService("IOAccelerator") { service in
            // Keep the utilization and model paired when multiple accelerators are present.
            if usage.utilization != nil { return }
            let statistics = property("PerformanceStatistics", of: service) as? [String: Any]
            let model = text(property("model", of: service))
            if let percent = (statistics?["Device Utilization %"] as? NSNumber)?.doubleValue,
               percent.isFinite {
                usage = GPUUsage(utilization: min(1, max(0, percent / 100)), name: model)
            } else if usage.name == nil {
                usage.name = model
            }
        }
        return usage
    }

    static func battery() -> BatteryStatus? {
        let power = powerSourceDescription()
        let registry = firstBatteryProperties()
        guard power != nil || (registry != nil && registry?["BatteryInstalled"] as? Bool != false) else {
            return nil
        }
        let current = registry?["CurrentCapacity"] as? Int ?? power?[kIOPSCurrentCapacityKey] as? Int ?? 0
        let maximum = registry?["MaxCapacity"] as? Int ?? power?[kIOPSMaxCapacityKey] as? Int ?? 0
        let level = maximum > 0 ? min(1, max(0, Double(current) / Double(maximum))) : 0

        let charging = registry?["IsCharging"] as? Bool ?? power?[kIOPSIsChargingKey] as? Bool ?? false
        let pluggedIn = registry?["ExternalConnected"] as? Bool
            ?? (power?[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
        let fullyCharged = registry?["FullyCharged"] as? Bool ?? power?[kIOPSIsChargedKey] as? Bool
            ?? (pluggedIn && level == 1)

        let batteryData = registry?["BatteryData"] as? [String: Any]
        let design = positiveCapacity(batteryData?["DesignCapacity"])
            ?? positiveCapacity(registry?["DesignCapacity"])
        let full = positiveCapacity(batteryData?["AppleRawMaxCapacity"])
            ?? positiveCapacity(batteryData?["FullChargeCapacity"])
            ?? positiveCapacity(batteryData?["NominalChargeCapacity"])
            ?? positiveCapacity(registry?["AppleRawMaxCapacity"])
            ?? positiveCapacity(registry?["FullChargeCapacity"])
            ?? positiveCapacity(registry?["NominalChargeCapacity"])
        let health = design.flatMap { design in full.map { Double($0) / Double(design) } }
        let condition = (power?[kIOPSBatteryHealthKey] as? String).map { $0 == kIOPSGoodValue ? tr("正常", "Normal") : tr("建议维修", "Service Recommended") }
        let temperature = (registry?["Temperature"] as? NSNumber
            ?? batteryData?["Temperature"] as? NSNumber
            ?? registry?["VirtualTemperature"] as? NSNumber).map { $0.doubleValue / 100 }
        let adapterWatts = (registry?["AdapterDetails"] as? [String: Any])?["Watts"] as? Int

        let minutes: Int?
        if charging {
            minutes = estimatedMinutes(registry?["AvgTimeToFull"])
                ?? estimatedMinutes(power?[kIOPSTimeToFullChargeKey])
        } else if !pluggedIn {
            let remainingSeconds = IOPSGetTimeRemainingEstimate()
            let systemMinutes = remainingSeconds.isFinite && remainingSeconds >= 0
                && remainingSeconds / 60 < Double(0xffff) ? Int(remainingSeconds / 60) : nil
            minutes = estimatedMinutes(registry?["AvgTimeToEmpty"])
                ?? estimatedMinutes(power?[kIOPSTimeToEmptyKey])
                ?? systemMinutes
        } else {
            minutes = nil
        }

        return BatteryStatus(level: level, isCharging: charging, isPluggedIn: pluggedIn, isFullyCharged: fullyCharged,
                             cycleCount: registry?["CycleCount"] as? Int, designCapacity: design,
                             fullChargeCapacity: full, health: health, condition: condition,
                             temperature: temperature, timeRemainingMinutes: minutes, adapterWatts: adapterWatts)
    }

    static func productName() -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        return text(property("product-name", of: entry))
    }

    private static func powerSourceDescription() -> [String: Any]? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [AnyObject] else { return nil }
        for source in sources {
            if let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
               description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
               description[kIOPSIsPresentKey] as? Bool != false {
                return description
            }
        }
        return nil
    }

    private static func firstBatteryProperties() -> [String: Any]? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var properties: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS else {
            return nil
        }
        return properties?.takeRetainedValue() as? [String: Any]
    }

    private static func positiveCapacity(_ value: Any?) -> Int? {
        guard let value = value as? Int, value > 0 else { return nil }
        return value
    }

    private static func estimatedMinutes(_ value: Any?) -> Int? {
        guard let value = value as? Int, (0..<0xffff).contains(value) else { return nil }
        return value
    }

    private static func forEachService(_ className: String, body: (io_service_t) -> Void) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iterator) }

        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            body(service)
            IOObjectRelease(service)
        }
    }

    private static func property(_ key: String, of entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func text(_ value: Any?) -> String? {
        let decoded: String?
        if let data = value as? Data {
            decoded = String(bytes: data.prefix { $0 != 0 }, encoding: .utf8)
        } else {
            decoded = value as? String
        }
        guard let text = decoded?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
