import Foundation

enum DNSMode: String, Codable {
    case none, network, custom
}

enum PlanetKind: String, Codable {
    case official
    case custom
}

/// ZT_VirtualNetworkStatus（Core/include/ZeroTierOne.h，0..6）。
/// 跨进程契约（Extension → App）：StatusStore 与 ProviderReply 传原始枚举值，
/// 中文文案仅在展示层通过 displayName 生成——禁止用文案字符串做逻辑判断。
/// 核心未来新增状态码统一落 .unknown（兜底文案"未知"），两条读取路径行为一致。
enum ZTNetworkStatus: Int, Codable {
    case requestingConfiguration = 0   // REQUESTING_CONFIGURATION
    case ok = 1                        // OK
    case accessDenied = 2              // ACCESS_DENIED
    case notFound = 3                  // NOT_FOUND
    case portError = 4                 // PORT_ERROR
    case clientTooOld = 5              // CLIENT_TOO_OLD
    case authRequired = 6              // AUTHENTICATION_REQUIRED
    /// 核心报出的未来新增状态码（不在 0..6）。
    case unknown = -1

    init(coreStatus: Int32) {
        self = ZTNetworkStatus(rawValue: Int(coreStatus)) ?? .unknown
    }

    /// 展示文案（仅 UI 层使用）
    var displayName: String {
        switch self {
        case .requestingConfiguration: return loc("network.status.requestingConfiguration")
        case .ok: return loc("network.status.ok")
        case .accessDenied: return loc("network.status.accessDenied")
        case .notFound: return loc("network.status.notFound")
        case .portError: return loc("network.status.portError")
        case .clientTooOld: return loc("network.status.clientTooOld")
        case .authRequired: return loc("network.status.authRequired")
        case .unknown: return loc("network.status.unknown")
        }
    }

    /// 首次加入待控制器授权：核心报"需要认证"或"拒绝访问"均属正常流程。
    var isPendingAuthorization: Bool {
        self == .authRequired || self == .accessDenied
    }

    /// 需要弹窗提醒用户的异常（待授权不算，状态行显示即可）。
    var isAlertable: Bool {
        self == .notFound || self == .portError || self == .clientTooOld
    }
}

/// lastConflict 原始码（跨进程/UI 契约）：address=地址冲突 / subnet=网段冲突 /
/// timeout=连接服务器超时（旧版本自动断开时记录，现已改为无感循环重试不再写入，
/// 仅为遗留记录保留展示与清理）。
enum ConflictCode {
    static let address = "address"
    static let subnet = "subnet"
    static let timeout = "timeout"
}

/// 一套可独立切换的 Planet 配置。Network 与 Moon 均通过 planetId 归属于它。
struct PlanetProfile: Codable, Identifiable, Equatable {
    static let officialId = "official"
    static let official = PlanetProfile(id: officialId, name: "ZeroTier 官方",
                                        kind: .official, fileName: nil)

    var id: String
    var name: String
    var kind: PlanetKind
    /// 私有 Planet 在 datastore/planets 下的文件名；官方 Planet 使用 Core 内置文件。
    var fileName: String?
    /// 自定义图标名。语义:动物 key(如 "cat",对应 Assets 的 animal-cat.imageset);
    /// 有效 key 永久生效,未设置/旧值无效时按名称哈希回退(见 PlanetIcon)。
    var icon: String? = nil
    /// 自定义图标底色(#RRGGBB hex);nil 时按 id 哈希回退 ThemeManager tint。
    var iconColor: String? = nil

    /// UI 展示名：官方行星的存储名不翻译，展示时映射为本地化文案。
    var displayName: String {
        id == PlanetProfile.officialId ? loc("planet.official.name") : name
    }
}

/// 一条被用户停用的托管路由。匹配键 (target, via) 全等，与官方
/// {target, via} 路由对象同构；target 为规范化 CIDR 串
/// （NetworkFilter.normalizeTarget 产出），via 为网关地址、直连为 nil。
struct DisabledRoute: Codable, Equatable, Hashable {
    var target: String
    var via: String?
}

struct NetworkEntry: Codable, Identifiable, Equatable {
    var id: String { networkId }
    var networkId: String      // 16 位 hex
    var networkName: String
    var lastActivated: Bool
    /// 官方四设置之 allowManaged：off → 地址与路由全不进数据面（网络仍 join）
    var allowManaged: Bool = true
    /// 官方四设置之 allowGlobal：off → 剔除公网 IP 空间的地址与路由
    var allowGlobal: Bool = false
    /// 官方四设置之 allowDefault（旧名 routeViaZeroTier，语义未变：
    /// off 仅默认路由不生效，其余托管路由照常）
    var allowDefault: Bool = false
    var dnsMode: DNSMode
    var customDns: [String]
    /// nil 仅用于兼容升级前的数据，首次读取时会迁移到当时选中的 Planet。
    var planetId: String? = nil
    /// 最近一次断开原因原始码（"address"/"subnet"/"timeout"，见 ConflictCode）：
    /// 冲突自动断开时记录，卡片显示对应原因；再次手动开启时清除
    /// （timeout 仅旧版本遗留，新版本连接超时改为无感重试不再记录）。
    var lastConflict: String? = nil
    /// 按条停用的托管路由清单（UI 全量替换；匹配键 target+via 全等）。
    /// 断网/重启保留，删除网络随本结构整体清除
    var routesDisabled: [DisabledRoute] = []

    /// 旧字段 routeViaZeroTier 无损迁移为 allowDefault（语义等价，官方命名）
    private enum CodingKeys: String, CodingKey {
        case networkId, networkName, lastActivated
        case allowManaged, allowGlobal, allowDefault, routesDisabled
        case dnsMode, customDns, planetId, lastConflict
        case legacyRouteVia = "routeViaZeroTier"
    }

    init(networkId: String, networkName: String, lastActivated: Bool,
         allowManaged: Bool = true, allowGlobal: Bool = false, allowDefault: Bool = false,
         dnsMode: DNSMode, customDns: [String],
         planetId: String? = nil, lastConflict: String? = nil,
         routesDisabled: [DisabledRoute] = []) {
        self.networkId = networkId
        self.networkName = networkName
        self.lastActivated = lastActivated
        self.allowManaged = allowManaged
        self.allowGlobal = allowGlobal
        self.allowDefault = allowDefault
        self.dnsMode = dnsMode
        self.customDns = customDns
        self.planetId = planetId
        self.lastConflict = lastConflict
        self.routesDisabled = routesDisabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        networkId = try c.decode(String.self, forKey: .networkId)
        networkName = try c.decode(String.self, forKey: .networkName)
        lastActivated = try c.decode(Bool.self, forKey: .lastActivated)
        allowManaged = try c.decodeIfPresent(Bool.self, forKey: .allowManaged) ?? true
        allowGlobal = try c.decodeIfPresent(Bool.self, forKey: .allowGlobal) ?? false
        allowDefault = try c.decodeIfPresent(Bool.self, forKey: .allowDefault)
            ?? c.decodeIfPresent(Bool.self, forKey: .legacyRouteVia) ?? false
        dnsMode = try c.decodeIfPresent(DNSMode.self, forKey: .dnsMode) ?? .none
        customDns = try c.decodeIfPresent([String].self, forKey: .customDns) ?? []
        planetId = try c.decodeIfPresent(String.self, forKey: .planetId)
        lastConflict = try c.decodeIfPresent(String.self, forKey: .lastConflict)
        routesDisabled = try c.decodeIfPresent([DisabledRoute].self, forKey: .routesDisabled) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(networkId, forKey: .networkId)
        try c.encode(networkName, forKey: .networkName)
        try c.encode(lastActivated, forKey: .lastActivated)
        try c.encode(allowManaged, forKey: .allowManaged)
        try c.encode(allowGlobal, forKey: .allowGlobal)
        try c.encode(allowDefault, forKey: .allowDefault)
        try c.encode(dnsMode, forKey: .dnsMode)
        try c.encode(customDns, forKey: .customDns)
        try c.encodeIfPresent(planetId, forKey: .planetId)
        try c.encodeIfPresent(lastConflict, forKey: .lastConflict)
        try c.encode(routesDisabled, forKey: .routesDisabled)
    }
}

struct MoonEntry: Codable, Identifiable, Equatable {
    var id: String { String(format: "%016llx", worldId) }
    var worldId: UInt64
    var seed: UInt64
    var fromFile: Bool
    /// nil 仅用于兼容升级前的数据。
    var planetId: String? = nil

    /// moons.d 缓存文件路径
    var cacheFileURL: URL {
        AppGroup.planetStateDir(planetId ?? AppConfigStore.selectedPlanetId)
            .appendingPathComponent("moons.d", isDirectory: true)
            .appendingPathComponent(String(format: "%016llx.moon", worldId))
    }
}
