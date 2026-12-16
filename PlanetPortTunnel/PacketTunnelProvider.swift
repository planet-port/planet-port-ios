import NetworkExtension
import Network

enum TunnelError: LocalizedError {
    case socketCreateFailed(Int32)
    case socketBindFailed(Int32)
    case coreInitFailed

    var errorDescription: String? {
        switch self {
        case .socketCreateFailed(let code):
            return loc("tunnel.error.socketCreate \(code): \(String(cString: strerror(code)))")
        case .socketBindFailed(let code):
            return loc("tunnel.error.socketBind \(code): \(String(cString: strerror(code)))")
        case .coreInitFailed:
            return loc("tunnel.error.coreInit")
        }
    }
}

/// 隧道主体：
/// 核心生命周期、UDP 收发、后台任务驱动、网络配置→setTunnelNetworkSettings、
/// 配置同步（Darwin notify）、AppMessage 查询。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var bridge: ZTBridge?
    private var converter: FrameConverter?
    private var udpSocket: Int32 = -1
    private var udpThread: Thread?
    private var running = false
    private var bgTimer: DispatchSourceTimer?
    /// 闲置保活 timer（每 45s 每网络广播一帧，防 peer 路径/NAT 冷却死亡）
    private var keepaliveTimer: DispatchSourceTimer?
    private var joinedNetworks: Set<UInt64> = []
    private var orbitedMoons: Set<UInt64> = []
    /// 本隧道会话的行星（核心启动时捕获，之后不再读全局标记）：行星切换
    /// 重启窗口期旧会话仍在写状态，若实时读全局标记会把旧行星的状态写进
    /// 新行星的作用域。写入一律用本值。
    private var sessionPlanetId = ""
    /// 已应用的用户侧网络配置（nwid → 四设置+DNS），变更时热重配隧道
    private var appliedEntries: [UInt64: AppliedUserConfig] = [:]
    /// 用户侧配置快照：任一维度变更即重放该网络（热重配 diff 键）
    private struct AppliedUserConfig: Equatable {
        var allowManaged: Bool
        var allowGlobal: Bool
        var allowDefault: Bool
        var dnsMode: DNSMode
        var customDns: [String]
        var routesDisabled: [DisabledRoute]
    }
    /// op==2 的最近网络配置快照（nwid → cfg），聚合设置的输入
    private var networkConfigs: [UInt64: ZTNetworkConfigData] = [:]
    /// 聚合设置串行队列：快照读写、去抖、合并应用都在这里
    private let configQueue = DispatchQueue(label: "zt-settings")
    private var settingsWork: DispatchWorkItem?
    /// setTunnelNetworkSettings 单飞：应用中收到新配置置 dirty，完成后重跑
    private var applyingSettings = false
    private var settingsDirty = false
    /// 已生效配置签名（地址/路由/MTU/DNS 内容拼接）：内容一致则跳过重套
    /// settings（核心每约 60s 重推完整 netconf，无谓重配会扰动隧道接口）。
    /// 仅在应用成功后记录；拆数据面/停机时清除。
    private var appliedSignature: String? = nil
    /// 最近一次"设置应用失败"写入的文案。应用失败后若控制器侧恢复、设置重新
    /// 应用成功，且期间文案未被更高优先级状态（如致命身份冲突）覆盖，则比对
    /// 复位回运行中——不盲写，避免抹掉仍在生效的更高优先级状态。
    /// 读写在 configQueue（与 appliedSignature 同队列）
    private var applyFailureStatusText: String? = nil
    /// 隧道当前是否持有真实路由设置。全部网络失效时撤路由（换良性占位设置）；
    /// false 时跳过重复撤除。恢复由正常 apply 路径重套。
    private var hasAppliedSettings = false
    /// 已套用到隧道的首个 IPv4 地址（configQueue 读写）：wake 时探测它是否仍在 utun 上
    private var appliedV4: String? = nil
    private var configObserver: DarwinNotifyObserver?
    /// 网络路径监听：接口切换（Wi-Fi↔蜂窝）或断网恢复时重启核心
    private var pathMonitor: Network.NWPathMonitor?
    private let restartQueue = DispatchQueue(label: "zt-restart")
    private var restartWork: DispatchWorkItem?
    /// 排队中的重启是否无条件（restartQueue 访问）
    private var restartWorkForced = false
    private var lastPathInfo: (satisfied: Bool, ifType: Network.NWInterface.InterfaceType?)?
    /// UDP socket 绑定的出口 IPv4（s_addr；nil=绑定了 INADDR_ANY）。路径更新时与
    /// 当前出口比对，不同即重启核心（同类型切换无接口类型变化可依据）
    private var boundOutboundIP: UInt32? = nil
    /// UDP 收包线程代号：核心重启后旧线程自行退出，避免两个线程争抢新 socket
    private var udpGeneration = 0

    // MARK: - 生命周期

    override func startTunnel(options: [String : NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        do {
            try FileManager.default.createDirectory(at: AppGroup.datastore, withIntermediateDirectories: true)

            running = true

            // 1. 核心启动（UDP socket + ZTBridge + 收包线程 + join/orbit）
            try startCore()

            // 2. 后台任务 deadline 驱动 timer（对应 Android run() 循环）
            startBackgroundTimer()

            // 3. 监听 App 侧配置变更
            configObserver = DarwinNotifyObserver(name: AppConfigStore.configChangedNotification) { [weak self] in
                self?.applyConfig(fullSync: false)
            }

            // 3.5 闲置保活：周期广播防 peer 路径冷却（长闲置后直连 NAT 过期且无法自愈）
            let ka = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "zt-keepalive"))
            ka.schedule(deadline: .now() + .seconds(45), repeating: .seconds(45))
            ka.setEventHandler { [weak self] in self?.converter?.sendKeepalive() }
            ka.resume()
            keepaliveTimer = ka

            // 4. 网络路径监听：切换/恢复时重启核心
            startPathMonitor()

            // 5. tun 读循环
            readPacketsLoop()

            completionHandler(nil)
        } catch {
            restartQueue.sync {
                self.stopCore()
            }
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            StatusStore.tunnelStatus = loc("tunnel.status.startFailed \(detail)")
            StatusStore.postChange()
            completionHandler(error)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        running = false
        pathMonitor?.cancel()
        pathMonitor = nil
        bgTimer?.cancel(); bgTimer = nil
        keepaliveTimer?.cancel(); keepaliveTimer = nil
        configQueue.async { [weak self] in
            self?.settingsWork?.cancel()
            self?.settingsWork = nil
            self?.networkConfigs = [:]
            self?.appliedSignature = nil
            self?.hasAppliedSettings = false
            self?.appliedV4 = nil
            self?.applyFailureStatusText = nil
        }
        // 与 restartQueue 上在飞的 restartCore 串行化（sync 屏障）：等其 stop/start
        // 走完再统一停核——消除两线程并发 stopCore 的 udpSocket 双关竞态与
        // "停机后僵尸隧道"窗口（restartCore 中途的 running 复查会放弃重启）
        restartQueue.sync {
            self.restartWork?.cancel()
            self.restartWork = nil
            self.restartWorkForced = false
            self.stopCore()
        }
        StatusStore.tunnelStatus = loc("tunnel.status.stopped")
        StatusStore.online = false
        StatusStore.pathSatisfied = true
        StatusStore.networkStatuses = [:]
        StatusStore.networkConflicts = [:]
        StatusStore.networkNames = [:]
        StatusStore.postChange()
        completionHandler()
    }

    /// 休眠期间系统可拆掉隧道的网络配置（地址/路由/DNS），拆掉后隧道进程与核心
    /// 都活着、App 显示在线，但流量进不了 utun。唤醒在锁屏期间每分钟都会来一次
    /// （后台暗唤醒），不能无条件重套——只在本隧道地址确实不在 utun 上时重申。
    override func wake() {
        // 同类型换 IP 若未伴随路径回调则无从探测，借暗唤醒每分钟一次的 wake 兜底比对出口
        restartQueue.async { [weak self] in
            guard let self, self.running else { return }
            self.scheduleRestart(checkOutbound: true)
        }
        configQueue.async { [weak self] in
            guard let self, self.running, let ip = self.appliedV4 else { return }
            guard !RoutePlanner.hasIPv4Address(ip) else { return }
            self.appliedSignature = nil
            self.scheduleSettingsApply()
            self.diagLog("wake 隧道地址丢失，重申网络配置")
        }
    }

    /// 核心 + UDP socket 启动（startTunnel 与网络切换重启共用）
    private func startCore() throws {
        // 捕获本会话行星（状态作用域键，见 sessionPlanetId 注释）
        sessionPlanetId = AppConfigStore.activePlanetId
        // 1. UDP socket 绑定 ZeroTier 标准端口 9994。
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw TunnelError.socketCreateFailed(errno) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(9994).bigEndian
        // 绑定出口源 IP（UDP connect 探测内核路由决策获得）：固定源地址不改变
        // 路由查找，sendto 仍走 unscoped 默认路由；IP_BOUND_IF 的 scoped 查找
        // 在 extension 环境不可用。网络切换（类型变化或出口 IP 变化）由 restartCore 重新探测当前出口。
        let outbound = RoutePlanner.probeOutboundV4()
        if let ip = outbound?.ip {
            addr.sin_addr = ip
        } else {
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        }
        guard bind(fd, sockaddrPtr(&addr), socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 else {
            let code = errno
            close(fd)
            throw TunnelError.socketBindFailed(code)
        }
        udpSocket = fd
        boundOutboundIP = outbound?.ip.s_addr

        // 2. 核心与帧转换层
        let b = ZTBridge()
        wireCallbacks(bridge: b)
        guard b.start(withDataStorePath: AppGroup.datastore.path) else {
            throw TunnelError.coreInitFailed
        }
        bridge = b
        converter = FrameConverter(bridge: b)

        StatusStore.coreVersion = ZTBridge.coreVersion()
        StatusStore.nodeId = String(format: "%010llx", b.nodeAddress())
        StatusStore.networkConflicts = [:]   // 上次运行若被系统强杀，stopTunnel 不会执行，此处兜底清残留
        StatusStore.networkNames = [:]       // 同上；重启后首份完整 netconf（磁盘缓存装载）即刻重写
        StatusStore.tunnelStatus = loc("tunnel.status.running")
        StatusStore.postChange()

        // 3. UDP 收包线程（代号递增，旧线程在 socket 关闭后自行退出）
        udpGeneration += 1
        let generation = udpGeneration
        let t = Thread(block: { [weak self] in self?.udpReceiveLoop(generation: generation) })
        t.name = "zt-udp"
        t.start()
        udpThread = t

        // 4. 重启场景：核心状态清零，按已记录的 join/orbit 集合恢复成员关系，
        //    并清空 appliedEntries 强制重配隧道（拿到新网络的物理信息）。
        if !joinedNetworks.isEmpty || !orbitedMoons.isEmpty {
            let moons = AppConfigStore.readActiveMoons()
            for nwid in joinedNetworks { b.join(nwid) }
            for worldId in orbitedMoons {
                if let moon = moons.first(where: { $0.worldId == worldId }) {
                    b.orbit(worldId, seed: moon.seed)
                }
            }
            appliedEntries = [:]
            // 配置快照随旧核心失效，等待新核心的 CONFIG_UPDATE 重建。
            // 已生效签名必须一并清掉：重启前后地址/路由/DNS 内容相同，幂等闸门
            // 会跳过 setTunnelNetworkSettings——而系统在休眠/网络切换后已不再
            // 持有隧道原有的网络配置（进 utun 的流量为 0，核心却 ONLINE），
            // 只有重套才能重申，否则直到用户手动断开重连才恢复
            configQueue.async {
                self.networkConfigs = [:]
                self.appliedSignature = nil
            }
        }

        // 5. join 已配置网络 + orbit moons
        applyConfig(fullSync: true)
    }

    /// 核心 + UDP socket 停止（stopTunnel 与网络切换重启共用）
    private func stopCore() {
        if udpSocket >= 0 {
            let fd = udpSocket
            udpSocket = -1
            // 关闭 socket 使阻塞的 recvfrom 返回，收包线程随后检测到代号过期退出
            close(fd)
        }
        udpThread = nil
        bridge?.shutdown()
        bridge = nil
        converter = nil
    }

    /// 重启核心（网络切换/连接超时重试共用）：身份/网络配置持久化在磁盘，1~2 秒内恢复
    private func restartCore() {
        guard running else { return }
        StatusStore.tunnelStatus = loc("tunnel.status.reconnecting")
        StatusStore.online = false
        StatusStore.postChange()
        stopCore()
        // 停机竞态护栏：stopTunnel 可能恰在本协程 stopCore 之后置 running=false，
        // 继续启动会拉起已清理完毕的"僵尸隧道"
        guard running else {
            NSLog("[ZT] restartCore aborted (tunnel stopping)")
            return
        }
        do {
            try startCore()
            NSLog("[ZT] core restarted on network change")
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            StatusStore.tunnelStatus = loc("tunnel.status.reconnectFailed \(detail)")
            StatusStore.postChange()
        }
    }

    // MARK: - 核心回调

    private func wireCallbacks(bridge: ZTBridge) {
        // 核心帧回调（callbackQueue 串行队列上）→ 按 nwid 分流剥头写 tun
        bridge.onFrame = { [weak self] nwid, srcMac, dstMac, etherType, vlanId, frame in
            guard let self, let converter = self.converter else { return }
            let packets = converter.handleFrameFromCore(nwid: nwid, srcMac: srcMac, dstMac: dstMac,
                                                        etherType: etherType, frame: frame)
            guard !packets.isEmpty else { return }
            self.packetFlow.writePackets(packets.map(\.0),
                                         withProtocols: packets.map { NSNumber(value: $0.1) })
        }

        // 物理发包：sendto
        bridge.onSendPacket = { [weak self] data, remoteAddr in
            guard let self, self.udpSocket >= 0,
                  remoteAddr.count >= MemoryLayout<sockaddr_storage>.size else { return -1 }
            var ss = sockaddr_storage()
            _ = remoteAddr.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                guard let base = raw.baseAddress else { return false }
                memcpy(&ss, base, MemoryLayout<sockaddr_storage>.size)
                return true
            }
            var sent = -1
            let addrLen: socklen_t
            switch Int32(ss.ss_family) {
            case AF_INET:
                addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            case AF_INET6:
                addrLen = socklen_t(MemoryLayout<sockaddr_in6>.size)
            default:
                return EAFNOSUPPORT
            }
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.baseAddress else { return }
                sent = sendto(self.udpSocket, base, data.count, 0,
                              sockaddrPtr(&ss), addrLen)
            }
            if sent == data.count { return 0 }
            return Int32(sent < 0 ? errno : EMSGSIZE)
        }

        // 网络配置变更
        bridge.onNetworkConfig = { [weak self] nwid, op, cfg in
            self?.handleNetworkConfig(nwid: nwid, op: op, cfg: cfg)
        }

        // 事件
        bridge.onEvent = { event, _ in
            switch event {
            case "ONLINE":
                StatusStore.online = true
                StatusStore.postChange()
            case "OFFLINE":
                StatusStore.online = false
                StatusStore.postChange()
            case "FATAL_ERROR_IDENTITY_COLLISION":
                StatusStore.tunnelStatus = loc("tunnel.status.fatalConflict")
                StatusStore.postChange()
            default:
                break
            }
        }
    }

    // MARK: - 网络配置 → 聚合设置（合并单次应用）

    private func handleNetworkConfig(nwid: UInt64, op: Int32, cfg: ZTNetworkConfigData) {
        let nwidStr = String(format: "%016llx", nwid)
        diagLog("cfg \(nwidStr) op=\(op) status=\(cfg.status) addrs=\((cfg.assignedAddrs as [String]).count)")
        var statuses = StatusStore.networkStatuses
        statuses[StatusStore.scopedKey(planetId: sessionPlanetId, nwid: nwidStr)] = Int(cfg.status)
        StatusStore.networkStatuses = statuses
        // 名称随状态同一通知透出：App 卡片即刻回填，不等 5s 轮询反查。
        // DOWN/DESTROY 回调也写（核心缓存名不会比已回填的旧）、key 不删
        // （残留随 stopTunnel/行星切换清），均属有意行为。
        let name = cfg.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            var names = StatusStore.networkNames
            names[StatusStore.scopedKey(planetId: sessionPlanetId, nwid: nwidStr)] = name
            StatusStore.networkNames = names
        }
        StatusStore.postChange()

        // 状态展示所有回调都更新；隧道设置在"带地址的完整配置"时应用。
        // 核心语义（Network.cpp:1252/1846）：端口首次初始化后的第一份完整 netconf
        // （含磁盘缓存装载、首次加入的控制器下发）以 UP(1) 回调，仅后续更新才是
        // CONFIG_UPDATE(2)。只认 op==2 会漏掉首次加入的网络——磁盘有缓存后控制器
        // 重推才变成 2，表现为"新网络永远不生效/卡初始化，重开一次就好"。
        // 鸡生蛋规避（早期 UP 无地址时套设置会掐断物理路由）由地址判空天然覆盖。
        // 只接受 UP(1)/CONFIG_UPDATE(2)；DOWN(3)/DESTROY(4) 的回调可能仍带旧地址，
        // 误存会把已离开网络的残留配置塞回快照（日志实测 leave 时 op=4 status=1 addrs=1）。
        guard op == 1 || op == 2 else {
            diagLog("cfg \(nwidStr) 跳过（op=\(op) DOWN/DESTROY）")
            return
        }
        if (cfg.assignedAddrs as [String]).isEmpty {
            // 无地址的完整配置 = 被控制器剔除（吊销授权/移出网络）：清既有快照并
            // 重聚合，数据面撤除路径（valid.isEmpty 换良性占位设置）自然触发；否则
            // 旧快照滞留会让路由继续指向 TUN 成黑洞。首启 REQUESTING 中间态删不到
            // 快照，no-op 无害
            configQueue.async { [weak self] in
                guard let self else { return }
                if self.networkConfigs.removeValue(forKey: nwid) != nil {
                    self.scheduleSettingsApply()
                }
            }
            return
        }

        // 只登记快照；合并、冲突检测与单次应用统一走聚合路径（configQueue 串行）
        diagLog("cfg \(nwidStr) 入快照")
        configQueue.async { [weak self] in
            guard let self else { return }
            self.networkConfigs[nwid] = cfg
            self.scheduleSettingsApply()
        }
    }

    /// 诊断事件日志（滚动 40 条，App 诊断页读取；低频事件，直写共享区可接受）
    private func diagLog(_ line: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        var lines = StatusStore.eventLog.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lines.append("\(fmt.string(from: Date())) \(line)")
        if lines.count > 40 { lines.removeFirst(lines.count - 40) }
        StatusStore.eventLog = lines.joined(separator: "\n")
    }

    /// 去抖：连续的配置回调合并为一次应用（300ms 窗口，多网络回调不互相覆盖）
    private func scheduleSettingsApply() {
        settingsWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.applyAggregatedSettings() }
        settingsWork = work
        configQueue.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// 聚合应用：冲突检测 → 转换器上下文 → 合并地址/路由/MTU/DNS → 单次 setTunnelNetworkSettings。
    /// 激活顺序 = networks.json 中 lastActivated 记录的文件顺序；冲突后进入者让路。
    private func applyAggregatedSettings() {
        let entries = AppConfigStore.readActiveNetworks().filter { $0.lastActivated }
        diagLog("apply 文件激活=\(entries.map { String($0.networkId.suffix(4)) })")
        let disableIPv6 = AppGroup.defaults.bool(forKey: AppGroup.prefDisableIPv6)

        struct Item {
            let nwid: UInt64
            let entry: NetworkEntry
            let cfg: ZTNetworkConfigData
            let effective: NetworkFilter.Effective
            let v4: [String]
            let v6: [String]
        }
        // 没有可用地址的配置不进数据面（残缺设置同样会掐断物理路由）；
        // allowManaged off 的网络经四级过滤后同样为空，自然走此出口
        let items: [Item] = entries.compactMap { entry in
            guard let nwid = UInt64(entry.networkId, radix: 16), let cfg = networkConfigs[nwid] else { return nil }
            let effective = NetworkFilter.effective(entry: entry,
                                                    addresses: cfg.assignedAddrs as [String],
                                                    routes: cfg.routes as [String])
            let v4 = effective.addresses.filter { $0.contains(".") }
            let v6 = disableIPv6 ? [] : effective.addresses.filter { $0.contains(":") }
            guard !v4.isEmpty || !v6.isEmpty else { return nil }
            return Item(nwid: nwid, entry: entry, cfg: cfg, effective: effective, v4: v4, v6: v6)
        }

        // 冲突检测（后进入者让路）→ 状态透出（作用域键 + 原始码，App 层生成文案）
        let conflicts = NetworkContextMath.detectConflicts(items.map { ($0.nwid, $0.v4, $0.v6) })
        StatusStore.networkConflicts = conflicts.reduce(into: [String: String]()) { map, pair in
            map[StatusStore.scopedKey(planetId: sessionPlanetId,
                                      nwid: String(format: "%016llx", pair.key))] = pair.value.rawValue
        }
        StatusStore.postChange()
        // 转换器上下文：冲突网络不建（保留 join 仅展示状态）
        for item in items {
            converter?.updateNetworkInfo(nwid: item.nwid, enabled: conflicts[item.nwid] == nil,
                                         mac: item.cfg.mac, ipv4: item.v4, ipv6: item.v6,
                                         routes: item.effective.routes)
        }
        // 收敛：清理本次快照之外的网络上下文——读文件与 leave 并发时，
        // 在途应用可能把已离开网络的上下文加回（幽灵路由），以本次快照收敛。
        converter?.retainOnly(Set(items.map { $0.nwid }))
        let valid = items.filter { conflicts[$0.nwid] == nil }
        diagLog("apply items=\(items.map { String(format: "%016llx", $0.nwid) }) conflicts=\(conflicts.count) valid=\(valid.count)")
        if valid.isEmpty {
            // 全部网络失效（控制器吊销/无地址）：撤下数据面——留存旧设置会让系统
            // 路由继续指向隧道成黑洞（默认路由场景下全设备断网）。NE 无 fd 可关，
            // 等价动作是换上良性占位设置：地址取保留网段 198.18.0.1/32，路由仅其
            // 自身 /32，撤除 DNS（includedRoutes 传空会被系统按全量默认路由处理，
            // 黑洞更糟）。隧道保持存活，网络恢复后由正常 apply 路径重套。
            if hasAppliedSettings {
                let degraded = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
                degraded.mtu = NSNumber(value: 1280)
                let v4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.255"])
                v4.includedRoutes = [NEIPv4Route(destinationAddress: "198.18.0.1",
                                                 subnetMask: "255.255.255.255")]
                degraded.ipv4Settings = v4
                applySettingsSerial(degraded) { [weak self] error in
                    guard let self, self.running else { return }
                    if let error {
                        self.diagLog("撤路由失败: \(error.localizedDescription)")
                        let text = loc("tunnel.status.applyFailed \(error.localizedDescription)")
                        StatusStore.tunnelStatus = text
                        StatusStore.postChange()
                        self.applyFailureStatusText = text
                    } else {
                        self.hasAppliedSettings = false
                        self.appliedV4 = nil
                        self.diagLog("数据面已撤（隧道路由下线）")
                    }
                }
                // 立即清签名：同配置网络恢复时幂等闸门不得挡住重建
                appliedSignature = nil
            }
            StatusStore.applyTrace = """
            items=\(items.count) valid=0（无可用网络，数据面已撤/路由下线）
            快照 networkConfigs=\(networkConfigs.keys.map { String(format: "%016llx", $0) }.sorted())
            \(converter?.debugSummary() ?? "")
            """
            return
        }

        // 默认路由唯一性必须在聚合层兜底：per-entry 的 NetworkFilter.effective 只看
        // 本网络 allowDefault，看不见其余网络数——多网络（valid.count > 1）时控制器
        // 下发的 0.0.0.0/0、::/0 会在下面 per-item 展开漏进数据面，故非单网络接管
        // 一律在循环前遮蔽默认路由，判定仍走 NetworkFilter.isDefault（单口径）
        let allowDefault = valid.count == 1 && valid[0].entry.allowDefault
        let allV4 = valid.flatMap { $0.v4 }
        let allV6 = valid.flatMap { $0.v6 }
        // 物理 on-link 子网从隧道路由中挖除：ZT managed routes 会覆盖本机物理局域网，
        // 把本地网关/DNS 抓进隧道黑洞。前缀差集（挖洞）不用 excludedRoutes——
        // 分流场景下后者属未定义行为，实测（iOS 26）会扰动物理路由殃及全局上网。
        let v4Holes = RoutePlanner.physicalOnLinkPrefixes4(excludingNetworksOf: allV4)
        let v6Holes = RoutePlanner.physicalOnLinkPrefixes6(excludingNetworksOf: allV6)

        var v4Routes: [NEIPv4Route] = []
        var seenV4 = Set<String>()
        func appendV4(_ routes: [NEIPv4Route]) {
            for r in routes where seenV4.insert("\(r.destinationAddress)/\(r.destinationSubnetMask)").inserted {
                v4Routes.append(r)
            }
        }
        var v6Routes: [NEIPv6Route] = []
        var seenV6 = Set<String>()
        func appendV6(_ routes: [NEIPv6Route]) {
            for r in routes where seenV6.insert("\(r.destinationAddress)/\(r.destinationNetworkPrefixLength)").inserted {
                v6Routes.append(r)
            }
        }
        if allowDefault {
            appendV4(RoutePlanner.expandV4("0.0.0.0/0", subtracting: v4Holes))
            appendV6(RoutePlanner.expandV6("::/0", subtracting: v6Holes))
        }
        for item in valid {
                        // 分配地址本身不会自动保证其直连网段进入 Packet Tunnel。
            for address in item.v4 {
                appendV4([RoutePlanner.route(RoutePlanner.networkCIDR4(address))])
            }
            for address in item.v6 {
                appendV6([RoutePlanner.route6(RoutePlanner.networkCIDR6(address))])
            }
            let routes = allowDefault ? item.effective.routes
                                      : item.effective.routes.filter { !NetworkFilter.isDefault($0) }
            for r in routes where r.contains(".") {
                appendV4(RoutePlanner.expandV4(r, subtracting: v4Holes))
            }
            for r in routes where r.contains(":") {
                appendV6(RoutePlanner.expandV6(r, subtracting: v6Holes))
            }
        }

        // 诊断追踪：本次聚合应用的完整决策快照（App 诊断页读取，排查"已连接但不通"）
        var trace: [String] = ["items=\(items.count) valid=\(valid.count)"]
        for i in items {
            trace.append("item \(String(format: "%016llx", i.nwid)) v4=\(i.v4) v6=\(i.v6) conflict=\(conflicts[i.nwid]?.rawValue ?? "-")")
        }
        trace.append("快照 networkConfigs=\(networkConfigs.keys.map { String(format: "%016llx", $0) }.sorted())")
        trace.append("includedV4=" + v4Routes.map { "\($0.destinationAddress)/\($0.destinationSubnetMask)" }.joined(separator: ", "))
        trace.append("includedV6=" + v6Routes.map { "\($0.destinationAddress)/\($0.destinationNetworkPrefixLength)" }.joined(separator: ", "))
        // 核心侧 peer 可达性摘要（与数据面计数同屏对照：ARP 无回应时先看对端路径是否还活着）
        let peers = (bridge?.peers() ?? [])
        let leafs = peers.filter { $0.role == 0 }
        let leafLine = leafs.prefix(10)
            .map { String(format: "%010llx", $0.address) + "(\($0.latency)ms,\($0.path.isEmpty ? "relay" : $0.path))" }
            .joined(separator: " ")
        trace.append("peers leaf=\(leafs.count) moon=\(peers.filter { $0.role == 1 }.count) planet=\(peers.filter { $0.role == 2 }.count) [\(leafLine)]")
        if let sum = converter?.debugSummary() { trace.append(sum) }
        StatusStore.applyTrace = trace.joined(separator: "\n")
        NSLog("[PlanetPort] applyTrace\n%@", StatusStore.applyTrace)

        // 单网络维持三模式 DNS；多网络不设（默认路由已禁用，ZT DNS 无意义）
        let dnsServers: [String]
        if valid.count == 1 {
            switch valid[0].entry.dnsMode {
            case .network: dnsServers = (valid[0].cfg.dns as [String])
            case .custom: dnsServers = valid[0].entry.customDns
            case .none: dnsServers = []
            }
        } else {
            dnsServers = []
        }
        let mtus = valid.map { $0.cfg.mtu }.filter { $0 > 0 }
        let mtu = mtus.min() ?? 2800

        // 组播订阅（ARP broadcast + 各 v6 地址的请求节点组播，地址解析可达性的关键，
        // SDK 文档要求；组语义等价核心 MulticastGroup::deriveMulticastGroupForAddressResolution）。
        // 每次都发：核心按组去重幂等无代价，且 leave 会连带丢弃该网络的全部订阅
        // 记录，rejoin 后须重订——不能挂在闸门内或应用成功回调内
        for item in valid {
            if let ipv4 = item.v4.first.flatMap({ FrameConverter.parseIPv4(RoutePlanner.ipOnly($0)) }) {
                bridge?.multicastSubscribe(item.nwid, group: 0xffffffffffff, adi: UInt64(ipv4))
            }
            // v6：请求节点组播（33:33:ff:xx:xx:xx + ADI 0）——不订阅则对端内核的 NS
            // 到不了本端，NDP 应答与 DAD 应答路径无触发源；陈旧地址的订阅由应答侧
            // ctx.ipv6Addresses.contains 把关，无害
            for cidr in item.v6 {
                guard let addr = FrameConverter.parseIPv6Data(RoutePlanner.ipOnly(cidr)) else { continue }
                let group = NDPTable.multicastMAC(for: NDPTable.solicitedNodeMulticast(target: addr))
                bridge?.multicastSubscribe(item.nwid, group: group, adi: 0)
            }
        }

        // 幂等闸门：与当前生效配置内容一致则跳过重套（CONFIG_UPDATE 周期性重推）
        // （拆子表达式：长链式字符串拼接的编译器类型检查会超时）
        let sigV4 = allV4.joined(separator: ",")
        let sigV6 = allV6.joined(separator: ",")
        let sigV4Routes = v4Routes.map { "\($0.destinationAddress)/\($0.destinationSubnetMask)" }.joined(separator: ",")
        let sigV6Routes = v6Routes.map { "\($0.destinationAddress)/\($0.destinationNetworkPrefixLength)" }.joined(separator: ",")
        var signature = sigV4 + "|" + sigV6 + "|" + sigV4Routes + "|" + sigV6Routes
        signature += "|mtu=\(mtu)|dns=\(dnsServers.joined(separator: ","))"
        if signature == appliedSignature {
            diagLog("apply 幂等跳过（配置无变化）")
            return
        }
        let pendingSignature = signature

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: mtu)

        let v4Settings = NEIPv4Settings(addresses: allV4.map { RoutePlanner.ipOnly($0) },
                                        subnetMasks: allV4.map { RoutePlanner.subnetMask($0) })
        v4Settings.includedRoutes = v4Routes
        settings.ipv4Settings = v4Settings
        if !allV6.isEmpty {
            let v6Settings = NEIPv6Settings(addresses: allV6.map { RoutePlanner.ipOnly($0) },
                                            networkPrefixLengths: allV6.map { RoutePlanner.prefixLen($0) as NSNumber })
            v6Settings.includedRoutes = v6Routes
            settings.ipv6Settings = v6Settings
        }
        if !dnsServers.isEmpty {
            settings.dnsSettings = NEDNSSettings(servers: dnsServers)
        }

        applySettingsSerial(settings) { [weak self] error in
            guard let self, self.running else { return }
            if let error {
                self.diagLog("设置应用失败: \(error.localizedDescription)")
                let text = loc("tunnel.status.applyFailed \(error.localizedDescription)")
                StatusStore.tunnelStatus = text
                StatusStore.postChange()
                self.applyFailureStatusText = text
                return
            }
            self.diagLog("设置应用成功")
            // 仅应用成功后记录签名——失败不记，下次 apply 保留完整重试
            self.appliedSignature = pendingSignature
            self.hasAppliedSettings = true
            self.appliedV4 = allV4.first.map { RoutePlanner.ipOnly($0) }
            if let failed = self.applyFailureStatusText {
                self.applyFailureStatusText = nil
                if StatusStore.tunnelStatus == failed {
                    StatusStore.tunnelStatus = loc("tunnel.status.running")
                    StatusStore.postChange()
                }
            }
        }
    }

    /// setTunnelNetworkSettings 单飞：应用中收到新请求置 dirty，完成后重跑
    private func applySettingsSerial(_ settings: NEPacketTunnelNetworkSettings,
                                     completion: @escaping (Error?) -> Void) {
        if applyingSettings {
            settingsDirty = true
            return
        }
        applyingSettings = true
        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else { return }
            // completion 在 NE 内部队列直接回调；标志位读写与 dirty 重跑统一
            // hop 回 configQueue（与聚合应用同队列），消除跨队列无同步竞争。
            self.configQueue.async {
                self.applyingSettings = false
                completion(error)
                if self.settingsDirty {
                    self.settingsDirty = false
                    self.scheduleSettingsApply()   // 含失败分支：dirty 里是更新的配置，值得重试
                }
            }
        }
    }

    // MARK: - 配置同步

    /// fullSync=true：按配置全量 join；false：diff 增量（join/leave/orbit）
    private func applyConfig(fullSync: Bool) {
        guard let bridge else { return }
        let networks = AppConfigStore.readActiveNetworks()
        let moons = AppConfigStore.readActiveMoons()

        let wanted = Set(networks.filter { $0.lastActivated }.compactMap { UInt64($0.networkId, radix: 16) })
        // join 新增
        for nwid in wanted where !joinedNetworks.contains(nwid) {
            bridge.join(nwid)
            joinedNetworks.insert(nwid)
        }
        // leave 移除：立即删数据面上下文并重套聚合设置
        diagLog("applyConfig wanted=\(wanted.map { String(format: "%016llx", $0) }) joined=\(joinedNetworks.map { String(format: "%016llx", $0) })")
        for nwid in joinedNetworks where !wanted.contains(nwid) {
            diagLog("leave \(String(format: "%016llx", nwid))")
            bridge.leave(nwid)
            joinedNetworks.remove(nwid)
            converter?.removeNetwork(nwid: nwid)
            configQueue.async { [weak self] in
                self?.networkConfigs.removeValue(forKey: nwid)
                self?.scheduleSettingsApply()
            }
        }
        // orbit moons（join 后自动 orbit 全部已配置 moon）
        for moon in moons where !orbitedMoons.contains(moon.worldId) {
            bridge.orbit(moon.worldId, seed: moon.seed)
            orbitedMoons.insert(moon.worldId)
        }
        // 用户侧配置（四设置/DNS）变更 → 热重配隧道
        for nwid in joinedNetworks {
            let entry = networks.first { UInt64($0.networkId, radix: 16) == nwid }
            let user = AppliedUserConfig(
                allowManaged: entry?.allowManaged ?? true,
                allowGlobal: entry?.allowGlobal ?? false,
                allowDefault: entry?.allowDefault ?? false,
                dnsMode: entry?.dnsMode ?? DNSMode.none,
                customDns: entry?.customDns ?? [],
                routesDisabled: entry?.routesDisabled ?? [])
            if appliedEntries[nwid] != user {
                appliedEntries[nwid] = user
                if let cfg = bridge.networkConfig(nwid) {
                    handleNetworkConfig(nwid: nwid, op: 2, cfg: cfg)
                }
            }
        }
        if fullSync {
            StatusStore.tunnelStatus = loc("tunnel.status.running")
        }
    }

    // MARK: - 网络路径监听

    private func startPathMonitor() {
        let monitor = Network.NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(path)
        }
        monitor.start(queue: restartQueue)
    }

    /// 接口类型变化（Wi-Fi↔蜂窝↔有线）或断网恢复时，防抖后重启核心。
    /// 核心缓存的直连路径基于旧网络的 NAT 映射，接口切换后全部失效且无法主动重置。
    /// 同类型切换（Wi-Fi↔Wi-Fi、蜂窝重拨）路径始终 satisfied、类型不变，上面两条
    /// 判定都碰不到；但 UDP socket 绑死旧出口 IP，sendto 会全部失败且核心无从得知，
    /// 故路径可用时延迟比对出口 IP，与绑定值不同才重启（比对放在去抖之后，避开
    /// 路径已报 satisfied 而路由表尚未切换的瞬间）。
    private func handlePathUpdate(_ path: Network.NWPath) {
        guard running else { return }
        let info: (Bool, Network.NWInterface.InterfaceType?) =
            (path.status == .satisfied, path.availableInterfaces.first?.type)
        defer { lastPathInfo = info }
        // 物理路径可用性逐次透出（含首次基线回调），App 即时显示"无网络"，
        // 不等核心 30s 超时的 OFFLINE 事件
        if StatusStore.pathSatisfied != info.0 {
            StatusStore.pathSatisfied = info.0
            StatusStore.postChange()
        }
        guard let last = lastPathInfo else { return }  // 首次回调仅记录基线

        let regained = !last.satisfied && info.0
        let switched = last.satisfied && info.0
            && last.1 != nil && info.1 != nil && last.1 != info.1
        if regained || switched {
            scheduleRestart(checkOutbound: false)
            NSLog("[ZT] network path changed (\(String(describing: last.1)) -> \(String(describing: info.1))), core restart scheduled")
        } else if info.0 {
            scheduleRestart(checkOutbound: true)
        }
    }

    /// checkOutbound=false：无条件重启；true：仅当出口 IP 与 socket 绑定值不同时重启。
    /// 排队是 last-wins，但已排队的无条件重启不能被后续的条件重启降级顶掉。
    private func scheduleRestart(checkOutbound: Bool) {
        if checkOutbound, restartWorkForced { return }
        restartWork?.cancel()
        restartWorkForced = !checkOutbound
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            self.restartWorkForced = false
            if checkOutbound {
                // 绑定值 nil（INADDR_ANY）视为未 pin：一旦出现 v4 出口即重启 pin 上，
                // 否则多 PDN 场景下源地址不固定
                guard let current = RoutePlanner.probeOutboundV4()?.ip.s_addr else {
                    if self.boundOutboundIP != nil {
                        self.diagLog("v4 出口消失，跳过重启比对")
                    }
                    return
                }
                if let bound = self.boundOutboundIP, bound == current { return }
                self.diagLog("出口 IP 变化，重启核心")
            }
            self.restartCore()
        }
        restartWork = work
        restartQueue.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    // MARK: - UDP 收包与后台任务

    private func udpReceiveLoop(generation: Int) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while running && udpGeneration == generation {
            let fd = udpSocket
            guard fd >= 0 else { break }
            var from = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = recvfrom(fd, &buf, buf.count, 0, sockaddrPtr(&from), &len)
            guard n > 0 else { continue }
            let ss = Data(bytes: &from, count: MemoryLayout<sockaddr_storage>.size)
            // 拷贝后投递，避免 buf 复用竞争
            _ = bridge?.processWirePacket(Data(buf[0..<n]), remoteAddr: ss)
        }
    }

    private func startBackgroundTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "zt-bg"))
        timer.schedule(deadline: .now() + .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // 一次性调度靠 handler 自我续期；restartCore 的 stopCore→startCore 之间
            // bridge 短暂为 nil，此时若直接 return 不续期，timer 就此永久停摆：
            // 核心不再跑后台任务（不算 ONLINE、不发 HELLO/配置请求），只能手动重连
            let next: Int64
            if let bridge = self.bridge {
                let deadline = bridge.processBackgroundTasks()
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                next = max(50, min(deadline - now, 100))
            } else {
                next = 50
            }
            timer.schedule(deadline: .now() + .milliseconds(Int(next)))
        }
        timer.resume()
        bgTimer = timer
    }

    private func readPacketsLoop() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self, let converter = self.converter else { return }
            converter.handlePacketsFromTun(packets)
            if self.running {
                self.readPacketsLoop()
            }
        }
    }

    // MARK: - App 查询（sendProviderMessage）

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let req = try? JSONDecoder().decode(ProviderRequest.self, from: messageData) else {
            completionHandler?(nil)
            return
        }
        var reply = ProviderReply(peers: nil, nodeId: nil, online: nil, coreVersion: nil, networkConfig: nil)
        switch req.type {
        case "peers":
            reply.peers = bridge?.peers().map {
                PeerEntry(address: String(format: "%010llx", $0.address),
                          // ZT_PeerRole: 0 leaf / 1 moon / 2 planet
                          role: ["leaf", "moon", "planet"][max(0, min(2, Int($0.role)))],
                          version: $0.version,
                          latency: Int($0.latency),
                          path: $0.path)
            } ?? []
        case "status":
            if let s = bridge?.nodeStatus() {
                reply.nodeId = String(format: "%010llx", s.address)
                reply.online = s.online
            }
            reply.coreVersion = ZTBridge.coreVersion()
        case "networkConfig":
            if let nwid = req.nwid.flatMap({ UInt64($0, radix: 16) }),
               let cfg = bridge?.networkConfig(nwid) {
                reply.networkConfig = NetworkConfigSnapshot(
                    nwid: String(format: "%016llx", cfg.nwid),
                    name: cfg.name,
                    status: ZTNetworkStatus(coreStatus: cfg.status),
                    type: cfg.type == 1 ? "PUBLIC" : "PRIVATE",
                    mac: String(format: "%012llx", cfg.mac),
                    mtu: Int(cfg.mtu),
                    broadcastEnabled: cfg.broadcastEnabled,
                    bridge: cfg.bridge,
                    assignedAddrs: cfg.assignedAddrs,
                    routes: cfg.routes,
                    dns: cfg.dns)
            }
        case "restartCore":
            // 连接超时重试：与网络切换重启共用 restartCore（restartQueue 串行，
            // 避免 stop/start 交错）；应答受理即回，重启结果经状态通知送达
            restartQueue.async { [weak self] in self?.restartCore() }
        default:
            break
        }
        completionHandler?(try? JSONEncoder().encode(reply))
    }

    // MARK: - 工具

    /// 路由数学与接口探测见 RoutePlanner（前缀差集、CIDR 换算、出口探测）。
    /// 网络状态文案映射见 ZTNetworkStatus（Shared/Models.swift）。
}

private func sockaddrPtr(_ p: UnsafeMutablePointer<sockaddr_in>) -> UnsafeMutablePointer<sockaddr> {
    UnsafeMutableRawPointer(p).assumingMemoryBound(to: sockaddr.self)
}

private func sockaddrPtr(_ p: UnsafeMutablePointer<sockaddr_storage>) -> UnsafeMutablePointer<sockaddr> {
    UnsafeMutableRawPointer(p).assumingMemoryBound(to: sockaddr.self)
}
