import Foundation

/// 每网络托管配置过滤引擎（纯函数、无状态）。
/// 四级优先级：allowManaged → allowGlobal → allowDefault → routesDisabled，
/// 语义对齐官方 ZeroTier per-network 设置（见 spec 2026-12-04）。
/// App 与 Tunnel 双 target 共用，故不引入 NetworkExtension 类型；
/// 数据面（NE 路由展开、converter 喂入）与 UI 的不可停用判定都必须经
/// 此处，禁止各处散落过滤条件——口径分裂是路由类 bug 的历史源头。
enum NetworkFilter {

    /// 过滤结果：地址与路由均为原样字符串（CIDR；路由可带 via）
    struct Effective: Equatable {
        var addresses: [String]
        var routes: [String]
    }

    // MARK: - 四级过滤

    static func effective(entry: NetworkEntry, addresses: [String], routes: [String]) -> Effective {
        guard entry.allowManaged else { return Effective(addresses: [], routes: []) }
        let addrs = entry.allowGlobal ? addresses : addresses.filter { !isGlobal($0) }
        let rts = routes.filter { route in
            if !entry.allowGlobal && isGlobal(route) { return false }
            if !entry.allowDefault && isDefault(route) { return false }
            if isDisabled(route, in: entry.routesDisabled) { return false }
            return true
        }
        return Effective(addresses: addrs, routes: rts)
    }

    // MARK: - 路由串解析

    /// "10.0.0.0/24 via 10.0.0.1" → ("10.0.0.0/24", "10.0.0.1")。
    /// target 经规范化（地址回写、主机位归零、前缀裸数字），与
    /// DisabledRoute 存储键同构——两侧同函数变换，字符串漂移不致失配。
    static func split(_ route: String) -> (target: String, via: String?) {
        let parts = route.split(separator: " ").map(String.init)
        guard let first = parts.first else { return (route, nil) }
        // 串格式固定为 "dest/prefix via gw"（ZTBridge 序列化），网关在第 3 个 token
        if parts.count >= 3, parts[1] == "via" { return (normalizeTarget(first), parts[2]) }
        return (normalizeTarget(first), nil)
    }

    /// 路由串 → 停用匹配键
    static func disabledKey(_ route: String) -> DisabledRoute {
        let s = split(route)
        return DisabledRoute(target: s.target, via: s.via)
    }

    /// 该路由是否被逐条停用（target+via 全等）
    static func isDisabled(_ route: String, in list: [DisabledRoute]) -> Bool {
        list.contains(disabledKey(route))
    }

    /// 默认路由（0.0.0.0/0、::/0；可带 via）
    static func isDefault(_ route: String) -> Bool {
        let target = split(route).target
        return target == "0.0.0.0/0" || target == "::/0"
    }

    /// route target 是否命中任一分配地址的网段（网络自身网段）。
    /// 本段路由不可逐条停用——停用等于切断网络本段（desktop 首条启发式的语义修正）
    static func isOwnSubnet(_ route: String, addresses: [String]) -> Bool {
        let target = split(route).target
        return addresses.contains { networkCIDR4($0) == target || networkCIDR6($0) == target }
    }

    // MARK: - 公网判定（口径与 ZT 核心 InetAddress 一致）

    /// v4 非公网：私网 10/8、172.16/12、192.168/16，CGNAT 100.64/10，
    /// 环回 127/8，链路本地 169.254/16，组播/保留 224/4 及以上，未指定 0/8
    static func isGlobalV4(_ ip: UInt32) -> Bool {
        let p = (ip >> 24) & 0xff, q = (ip >> 16) & 0xff
        if p == 0 || p == 10 || p == 127 || p >= 224 { return false }
        if p == 172 && q >= 16 && q <= 31 { return false }
        if p == 192 && q == 168 { return false }
        if p == 169 && q == 254 { return false }
        if p == 100 && q >= 64 && q <= 127 { return false }
        return true
    }

    /// v6 非公网：ULA fc00::/7、链路本地 fe80::/10、组播 ff00::/8、
    /// :: 与 ::1（前 15 字节全零，未指定/环回一并视为非公网）
    static func isGlobalV6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes[0] & 0xfe == 0xfc { return false }
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return false }
        if bytes[0] == 0xff { return false }
        if bytes.prefix(15).allSatisfy({ $0 == 0 }) { return false }
        return true
    }

    /// CIDR 串（地址或路由 target）是否属公网空间。解析失败按非公网处理
    /// （保守：不接管无法判定的串）
    static func isGlobal(_ cidr: String) -> Bool {
        let ip = ipOnly(cidr)
        if ip.contains(".") {
            guard let v4 = parseV4(ip) else { return false }
            return isGlobalV4(v4)
        }
        var addr = in6_addr()
        guard inet_pton(AF_INET6, ip, &addr) == 1 else { return false }
        return isGlobalV6(withUnsafeBytes(of: addr) { Array($0) })
    }

    // MARK: - CIDR 规范化

    /// target 规范化：v4/v6 各走网络地址回写（主机位归零）+ 前缀裸数字。
    /// 无前缀时 v4 按 /32、v6 按 /128
    static func normalizeTarget(_ cidr: String) -> String {
        if ipOnly(cidr).contains(".") { return networkCIDR4(cidr) }
        return networkCIDR6(cidr)
    }

    static func networkCIDR4(_ cidr: String) -> String {
        guard let ip = parseV4(ipOnly(cidr)) else { return cidr }
        let prefix = min(prefixLen(cidr, v4Default: 32), 32)
        let mask = prefix == 0 ? UInt32(0) : UInt32.max << (32 - prefix)
        let network = ip & mask
        return String(format: "%u.%u.%u.%u/%u",
                      (network >> 24) & 0xff, (network >> 16) & 0xff,
                      (network >> 8) & 0xff, network & 0xff, prefix)
    }

    static func networkCIDR6(_ cidr: String) -> String {
        let prefix = min(prefixLen(cidr, v4Default: 128), 128)
        var addr = in6_addr()
        guard inet_pton(AF_INET6, ipOnly(cidr), &addr) == 1 else { return cidr }
        var bytes = withUnsafeBytes(of: addr) { Array($0) }
        for bit in Int(prefix)..<128 {
            bytes[bit / 8] &= ~(UInt8(1) << UInt8(7 - bit % 8))
        }
        var network = in6_addr()
        withUnsafeMutableBytes(of: &network) { $0.copyBytes(from: bytes) }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &network, &buf, socklen_t(buf.count)) != nil else { return cidr }
        return "\(String(cString: buf))/\(prefix)"
    }

    static func ipOnly(_ cidr: String) -> String {
        String(cidr.split(separator: "/").first ?? "")
    }

    static func prefixLen(_ cidr: String, v4Default: UInt32) -> UInt32 {
        let parts = cidr.split(separator: "/")
        return parts.count == 2 ? UInt32(parts[1]) ?? v4Default : v4Default
    }

    static func parseV4(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 <= 255 }) else { return nil }
        return (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
    }
}
