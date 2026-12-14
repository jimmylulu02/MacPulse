import Darwin
import Foundation
import SystemConfiguration

enum MonitorNetwork {
    static func counters() -> [String: IOCounters]? {
        var mib = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        for _ in 0..<2 {
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else { return nil }
            guard size > 0 else { return [:] }

            var bytes = [UInt8](repeating: 0, count: size)
            let status = bytes.withUnsafeMutableBytes { buffer in
                sysctl(&mib, UInt32(mib.count), buffer.baseAddress, &size, nil, 0)
            }
            if status == 0 {
                return bytes.withUnsafeBytes { parseRoutingMessages($0, length: min(size, $0.count)) }
            }
            guard errno == ENOMEM else { return nil }
        }
        return nil
    }

    static func primaryInterface() -> String? {
        guard let state = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any] else {
            return nil
        }
        return state[kSCDynamicStorePropNetPrimaryInterface as String] as? String
    }

    static func connectionType(_ name: String) -> String? {
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface],
              let interface = interfaces.first(where: { SCNetworkInterfaceGetBSDName($0) as String? == name }),
              let type = SCNetworkInterfaceGetInterfaceType(interface) else { return nil }
        switch type {
        case kSCNetworkInterfaceTypeIEEE80211: return "Wi-Fi"
        case kSCNetworkInterfaceTypeEthernet: return tr("以太网", "Ethernet")
        default: return nil
        }
    }

    static func ipv4(_ name: String) -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var addresses = first
        while let entry = addresses?.pointee {
            addresses = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == AF_INET,
                  String(cString: entry.ifa_name) == name else { continue }

            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: text)
            }
        }
        return nil
    }

    private static func parseRoutingMessages(_ buffer: UnsafeRawBufferPointer, length: Int) -> [String: IOCounters] {
        var counters = [String: IOCounters]()
        var offset = 0
        var nameBuffer = [CChar](repeating: 0, count: Int(IFNAMSIZ))

        while offset + 4 <= length {
            let messageLength = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            guard messageLength >= 4, messageLength <= length - offset else { break }
            defer { offset += messageLength }

            guard buffer[offset + 2] == RTM_VERSION, buffer[offset + 3] == RTM_IFINFO2,
                  messageLength >= MemoryLayout<if_msghdr2>.size else { continue }
            let message = buffer.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
            guard if_indextoname(UInt32(message.ifm_index), &nameBuffer) != nil else { continue }
            let name = String(cString: nameBuffer)
            guard name.hasPrefix("en") else { continue }
            counters[name] = IOCounters(incoming: message.ifm_data.ifi_ibytes, outgoing: message.ifm_data.ifi_obytes)
        }
        return counters
    }
}
