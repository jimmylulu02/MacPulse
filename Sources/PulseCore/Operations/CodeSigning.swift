import Foundation
import Security

/// 代码签名的小工具：启动项检查和「这个启动项属于哪个应用」共用。
public enum CodeSigning {
    /// 是临时签名（ad-hoc）。这种签名谁都能做，里面写的 Team ID 也可以随便填。
    public static func isAdHoc(_ info: [String: Any]) -> Bool {
        guard let flags = info[kSecCodeInfoFlags as String] as? NSNumber else { return false }
        return SecCodeSignatureFlags(rawValue: flags.uint32Value).contains(.adhoc)
    }

    /// 签名信息里写的 Team ID，并且核实过是真的：证书链由 Apple 签发（开发者 ID、App Store 等），
    /// 叶子证书的 OU 就是这个 Team ID。临时签名、自签证书里写的 Team ID 都返回 nil。
    public static func genuineTeam(of code: SecStaticCode, info: [String: Any]) -> String? {
        guard !isAdHoc(info),
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              isPlausibleTeamID(team) else { return nil }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return nil }
        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess ? team : nil
    }

    /// Team ID 只由字母和数字组成（Apple 发的是 10 位）。别的字符不拼进签名要求里。
    static func isPlausibleTeamID(_ team: String) -> Bool {
        !team.isEmpty && team.count <= 20
            && team.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }
}
