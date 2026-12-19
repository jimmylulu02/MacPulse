import Foundation

/// 「目录路径 → 递归大小」表，供空间透镜在已扫描过的目录里往下钻时直接取用。
///
/// 和 `[String: UInt64]`（键是完整路径）查到的结果完全一样，只是存法更省：
/// 每个目录记「上级目录编号 + 自己的名字」，名字的字节放在同一块连续内存里，
/// 不再给每条完整路径单独分配一个字符串。扫描整个主目录（几十万个目录）时，
/// 常驻内存约为原来的五分之一。
///
/// 名字比较和 Swift 字符串的 `==` 一致（按 Unicode 规范等价），所以查找结果和原来逐字相同。
/// 值类型：复制是写时复制，可以在锁里取一份、锁外慢慢读。
struct DirectorySizeTable {
    /// 编号 0 是根目录「/」，其他目录的编号是在 nodes 里的位置加一。
    typealias ID = UInt32
    static let root: ID = 0

    private struct Node {
        var size: UInt64          // noSize 表示只是路径上的一级，没有记大小（或已失效）
        var parent: ID
        var nameStart: UInt32
        var hash: UInt32
        var nameCount: UInt16
        var nameIsASCII: Bool
    }

    private static let noSize = UInt64.max

    private var nodes: [Node] = []
    private var names: [UInt8] = []
    /// 开放寻址的散列表，存节点编号（0 表示空位），容量是 2 的幂。
    private var slots: [ID] = []
    private var rootSize: UInt64?

    var count: Int { nodes.count }

    /// 大约占用的内存（数组容量计）。
    var approximateBytes: Int {
        nodes.capacity * MemoryLayout<Node>.stride + names.capacity + slots.capacity * MemoryLayout<ID>.stride
    }

    // MARK: 按路径

    /// 路径对应的大小；没有记录返回 nil。
    func size(atPath path: String) -> UInt64? {
        guard let id = existingID(forPath: path) else { return nil }
        return size(of: id)
    }

    func size(of id: ID) -> UInt64? {
        if id == Self.root { return rootSize }
        let size = nodes[Int(id) - 1].size
        return size == Self.noSize ? nil : size
    }

    /// 路径已有的节点编号（路径上每一级都得已经存在）。
    func existingID(forPath path: String) -> ID? {
        var id = Self.root
        for name in Self.components(of: path) {
            guard let child = existingID(parent: id, name: name) else { return nil }
            id = child
        }
        return id
    }

    /// 某个目录下名为 name 的子目录记下的大小。
    func size(parent: ID, name: some StringProtocol) -> UInt64? {
        existingID(parent: parent, name: name).flatMap(size(of:))
    }

    /// 取得路径的节点编号，路径上缺的各级补上（不带大小）。
    mutating func id(forPath path: String) -> ID {
        var id = Self.root
        for name in Self.components(of: path) {
            id = insert(parent: id, name: name)
        }
        return id
    }

    /// 让路径本身和它所有的上级目录失效（和原来从字典里逐级删除一样）。
    mutating func invalidate(path: String) {
        var id = Self.root
        rootSize = nil
        for name in Self.components(of: path) {
            guard let child = existingID(parent: id, name: name) else { return }
            nodes[Int(child) - 1].size = Self.noSize
            id = child
        }
    }

    // MARK: 按编号

    /// 在 parent 下找名为 name 的目录，没有就新建（不带大小）。
    mutating func insert(parent: ID, name: some StringProtocol) -> ID {
        let hash = Self.hash(parent: parent, name: name)
        if let found = find(parent: parent, name: name, hash: hash) { return found }
        if (nodes.count + 1) * 4 > slots.count * 3 { grow() }
        var bytes = Array(name.utf8)
        // 名字超过 65535 字节在任何文件系统上都不可能；真遇到就截短，只影响缓存命中，不影响结果对错
        if bytes.count > Int(UInt16.max) { bytes.removeLast(bytes.count - Int(UInt16.max)) }
        let node = Node(size: Self.noSize, parent: parent, nameStart: UInt32(names.count), hash: hash,
                        nameCount: UInt16(bytes.count), nameIsASCII: bytes.allSatisfy { $0 < 0x80 })
        names.append(contentsOf: bytes)
        nodes.append(node)
        let id = ID(nodes.count)
        place(id, hash: hash)
        return id
    }

    mutating func setSize(_ size: UInt64, of id: ID) {
        if id == Self.root {
            rootSize = size
        } else {
            // UInt64.max 留作「没有大小」，真实的目录不可能这么大
            nodes[Int(id) - 1].size = min(size, Self.noSize - 1)
        }
    }

    /// 把另一张表（一次扫描量出来的）并进来，同一路径以新量的为准；没量过大小的条目不覆盖原有的。
    mutating func merge(_ other: DirectorySizeTable) {
        if let size = other.rootSize { rootSize = size }
        guard !other.nodes.isEmpty else { return }
        reserve(adding: other.nodes.count, nameBytes: other.names.count)
        // 子目录总是在上级目录之后加入的，所以按顺序处理时上级已经有了新编号
        var mapped = [ID](repeating: 0, count: other.nodes.count + 1)
        for (index, node) in other.nodes.enumerated() {
            let name = other.name(of: node)
            let id = insert(parent: mapped[Int(node.parent)], name: name)
            mapped[index + 1] = id
            if node.size != Self.noSize { nodes[Int(id) - 1].size = node.size }
        }
    }

    /// 扫描结束后去掉数组多留的空位，常驻内存只占实际用到的。
    mutating func trim() {
        if nodes.capacity > nodes.count + nodes.count / 8 { nodes = Self.tight(nodes) }
        if names.capacity > names.count + names.count / 8 { names = Self.tight(names) }
    }

    // MARK: 内部

    /// 复制到一块刚好够用的新内存（Array(x) 可能直接沿用原来那块大的）。
    private static func tight<Element>(_ array: [Element]) -> [Element] {
        var copy: [Element] = []
        copy.reserveCapacity(array.count)
        copy.append(contentsOf: array)
        return copy
    }

    /// 「/」本身是根；其余按「/」切开（保留空段，「/a//b」和「/a/b」不算同一个）。
    /// 按 UTF-8 字节里的「/」切，和文件系统一样：不能按 Swift 的 Character 切，名字以组合附加符号（例如 U+0301）开头时，
    /// 「/」和它合成一个字符，就切不开了（「normal/\u{0301}child」会被当成一个名字，失效时找不到「normal」）。
    static func components(of path: String) -> [Substring] {
        let utf8 = path.utf8
        guard !(utf8.count == 1 && utf8.first == UInt8(ascii: "/")) else { return [] }
        var parts = utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { Substring($0) }
        if utf8.first == UInt8(ascii: "/") { parts.removeFirst() }
        return parts
    }

    private static func hash(parent: ID, name: some StringProtocol) -> UInt32 {
        var hasher = Hasher()
        hasher.combine(parent)
        hasher.combine(String(name))       // String 的散列按 Unicode 规范等价，和 == 一致
        let value = hasher.finalize()
        return UInt32(truncatingIfNeeded: value ^ (value >> 32))
    }

    private func name(of node: Node) -> String {
        let start = Int(node.nameStart)
        return String(decoding: names[start..<start + Int(node.nameCount)], as: UTF8.self)
    }

    private func existingID(parent: ID, name: some StringProtocol) -> ID? {
        guard !slots.isEmpty else { return nil }
        return find(parent: parent, name: name, hash: Self.hash(parent: parent, name: name))
    }

    private func find(parent: ID, name: some StringProtocol, hash: UInt32) -> ID? {
        guard !slots.isEmpty else { return nil }
        let mask = slots.count - 1
        var slot = Int(hash) & mask
        while true {
            let id = slots[slot]
            if id == 0 { return nil }
            let node = nodes[Int(id) - 1]
            if node.hash == hash, node.parent == parent, matches(node, name) { return id }
            slot = (slot + 1) & mask
        }
    }

    private func matches(_ node: Node, _ name: some StringProtocol) -> Bool {
        let start = Int(node.nameStart)
        let stored = names[start..<start + Int(node.nameCount)]
        if stored.elementsEqual(name.utf8) { return true }
        // 字节不同但都是 ASCII，一定不相等；含非 ASCII 时按字符串规则（规范等价）再比一次
        if node.nameIsASCII && name.utf8.allSatisfy({ $0 < 0x80 }) { return false }
        return String(decoding: stored, as: UTF8.self) == String(name)
    }

    private mutating func place(_ id: ID, hash: UInt32) {
        let mask = slots.count - 1
        var slot = Int(hash) & mask
        while slots[slot] != 0 { slot = (slot + 1) & mask }
        slots[slot] = id
    }

    private mutating func reserve(adding count: Int, nameBytes: Int) {
        nodes.reserveCapacity(nodes.count + count)
        names.reserveCapacity(names.count + nameBytes)
        rehash(minimumCount: nodes.count + count)
    }

    private mutating func grow() {
        rehash(minimumCount: max(16, nodes.count * 2))
    }

    /// 散列表至少能放 minimumCount 个节点（装载率不超过 3/4）。
    private mutating func rehash(minimumCount: Int) {
        var capacity = max(16, slots.count)
        while minimumCount * 4 > capacity * 3 { capacity *= 2 }
        guard capacity != slots.count else { return }
        slots = [ID](repeating: 0, count: capacity)
        for (index, node) in nodes.enumerated() { place(ID(index + 1), hash: node.hash) }
    }
}
