import Darwin
import Foundation

enum SecurityChecks {
    enum Query {
        case sip, gatekeeper, fileVault, firewall

        var command: SystemCommand {
            switch self {
            case .sip: return SystemCommand(executable: "/usr/bin/csrutil", arguments: ["status"])
            case .gatekeeper: return SystemCommand(executable: "/usr/sbin/spctl", arguments: ["--status"])
            case .fileVault: return SystemCommand(executable: "/usr/bin/fdesetup", arguments: ["status"])
            case .firewall:
                return SystemCommand(executable: "/usr/libexec/ApplicationFirewall/socketfilterfw",
                                     arguments: ["--getglobalstate"])
            }
        }

        func parse(_ output: String) -> Bool? {
            let labels: (enabled: String, disabled: String)
            switch self {
            case .sip:
                labels = ("system integrity protection status: enabled", "system integrity protection status: disabled")
            case .gatekeeper:
                labels = ("assessments enabled", "assessments disabled")
            case .fileVault:
                labels = ("filevault is on", "filevault is off")
            case .firewall:
                labels = ("firewall is enabled", "firewall is disabled")
            }
            let normalized = output.lowercased()
            if normalized.contains(labels.enabled) { return true }
            if normalized.contains(labels.disabled) { return false }
            return nil
        }

        func read() async -> Bool? {
            let result = await command.run(timeout: 5, englishOutput: true)
            // spctl 在评估关闭时退出码是 1，但输出仍是明确的「assessments disabled」，所以不论成败都解析输出。
            return parse(result.output)
        }
    }

    static func check(home: URL) async -> SecurityStatus {
        async let sip = Query.sip.read()
        async let gatekeeper = Query.gatekeeper.read()
        async let fileVault = Query.fileVault.read()
        async let firewall = Query.firewall.read()
        let diskAccess = hasFullDiskAccess(home: home)
        return await SecurityStatus(sipEnabled: sip, gatekeeperEnabled: gatekeeper,
                                    fileVaultOn: fileVault, firewallEnabled: firewall, fullDiskAccess: diskAccess)
    }

    static func hasFullDiskAccess(home: URL) -> Bool {
        let database = home.appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db")
        do {
            let handle = try FileHandle(forReadingFrom: database)
            defer { try? handle.close() }
            return try handle.read(upToCount: 1)?.count == 1
        } catch {
            guard isMissingFile(error as NSError) else { return false }
            let safari = home.appendingPathComponent("Library/Safari", isDirectory: true)
            return (try? FileManager.default.contentsOfDirectory(at: safari, includingPropertiesForKeys: nil)) != nil
        }
    }

    private static func isMissingFile(_ error: NSError) -> Bool {
        switch error.domain {
        case NSCocoaErrorDomain:
            return error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError
        case NSPOSIXErrorDomain: return error.code == Int(ENOENT)
        default: return false
        }
    }
}
