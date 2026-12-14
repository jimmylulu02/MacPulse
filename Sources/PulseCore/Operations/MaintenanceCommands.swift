import Foundation

enum MaintenanceCommands {
    static func command(for task: MaintenanceTask) -> SystemCommand {
        switch task {
        case .flushDNS:
            return administratorCommand("/usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder")
        case .freeMemory:
            return administratorCommand("/usr/sbin/purge")
        case .reindexSpotlight:
            return administratorCommand("/usr/bin/mdutil -E /")
        case .rebuildLaunchServices:
            let framework = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks"
            let support = framework + "/LaunchServices.framework/Versions/A/Support"
            return SystemCommand(executable: support + "/lsregister",
                                 arguments: ["-kill", "-r", "-domain", "local", "-domain", "system", "-domain", "user"])
        case .verifyStartupDisk:
            return SystemCommand(executable: "/usr/sbin/diskutil", arguments: ["verifyVolume", "/"])
        }
    }

    static func administratorCommand(_ shellCommand: String) -> SystemCommand {
        let literal = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(literal)\" with administrator privileges"
        return SystemCommand(executable: "/usr/bin/osascript", arguments: ["-e", script])
    }

    static func run(_ task: MaintenanceTask) async -> MaintenanceOutcome {
        let result = await command(for: task).run(englishOutput: task.requiresAdmin)
        let cancelled = task.requiresAdmin && !result.succeeded
            && (result.output.contains("(-128)") || result.output.localizedCaseInsensitiveContains("User canceled"))
        return MaintenanceOutcome(task: task, succeeded: result.succeeded, cancelledByUser: cancelled,
                                  output: String(result.output.prefix(4000)))
    }
}
