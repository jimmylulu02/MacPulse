import Foundation
import Testing

/// 测试用的偏好设置：只存在内存里，什么也不写到 ~/Library/Preferences。
/// 以前每个测试各开一个有名字的偏好设置（suite），删掉内容之后磁盘上照样留下一个 plist，
/// 跑一遍测试就多几十个，累计到近两千个文件、约 7.7 MB。
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() {
        // 不带名字的就是本进程自己的那份；下面把读写全部接管了，不会碰到它
        super.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { values[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value }
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil }
    }

    override func set(_ value: Int, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func set(_ url: URL?, forKey defaultName: String) { set(url as Any?, forKey: defaultName) }

    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
    override func array(forKey defaultName: String) -> [Any]? { object(forKey: defaultName) as? [Any] }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { object(forKey: defaultName) as? [String: Any] }
    override func stringArray(forKey defaultName: String) -> [String]? { object(forKey: defaultName) as? [String] }
    override func url(forKey defaultName: String) -> URL? { object(forKey: defaultName) as? URL }
    override func integer(forKey defaultName: String) -> Int { (object(forKey: defaultName) as? NSNumber)?.intValue ?? 0 }
    override func float(forKey defaultName: String) -> Float { (object(forKey: defaultName) as? NSNumber)?.floatValue ?? 0 }
    override func double(forKey defaultName: String) -> Double { (object(forKey: defaultName) as? NSNumber)?.doubleValue ?? 0 }
    override func bool(forKey defaultName: String) -> Bool { (object(forKey: defaultName) as? NSNumber)?.boolValue ?? false }

    override func dictionaryRepresentation() -> [String: Any] { lock.withLock { values } }
    override func persistentDomain(forName domainName: String) -> [String: Any]? { lock.withLock { values } }
    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) { lock.withLock { values = domain } }
    override func removePersistentDomain(forName domainName: String) { lock.withLock { values = [:] } }
    override func synchronize() -> Bool { true }
}

/// 读写都留在内存里。
@Test func memoryDefaultsKeepEverythingInMemory() {
    let defaults = MemoryDefaults()
    let key = "memory-defaults-check-\(UUID().uuidString)"
    defaults.set(Data([1, 2]), forKey: key)
    defaults.set(2.5, forKey: key + ".d")
    defaults.set(Date(timeIntervalSince1970: 5), forKey: key + ".date")
    #expect(defaults.data(forKey: key) == Data([1, 2]))
    #expect(defaults.double(forKey: key + ".d") == 2.5)
    #expect(defaults.object(forKey: key + ".date") as? Date == Date(timeIntervalSince1970: 5))
    // 没有写进本进程真正的偏好设置
    #expect(UserDefaults.standard.object(forKey: key) == nil)
    defaults.removeObject(forKey: key)
    #expect(defaults.data(forKey: key) == nil)
}

/// 测试里不许再开有名字的偏好设置（每个都会在 ~/Library/Preferences 留下一个文件），一律用 MemoryDefaults。
@Test func testsDoNotCreatePreferenceFiles() throws {
    let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let needle = "UserDefaults(" + "suiteName"
    var offenders: [String] = []
    let files = try #require(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil))
    for case let file as URL in files where file.pathExtension == "swift" {
        if try String(contentsOf: file, encoding: .utf8).contains(needle) { offenders.append(file.lastPathComponent) }
    }
    #expect(offenders.isEmpty, "use MemoryDefaults() instead in \(offenders)")
}
