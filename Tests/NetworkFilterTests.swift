import XCTest

/// NetworkFilter 四级过滤：managed → global → default → 逐条停用
final class NetworkFilterTests: XCTestCase {

    private func entry(_ mutate: (inout NetworkEntry) -> Void = { _ in }) -> NetworkEntry {
        var e = NetworkEntry(networkId: "8056c2e21c000001", networkName: "n",
                             lastActivated: true, dnsMode: .none, customDns: [])
        mutate(&e)
        return e
    }

    // MARK: allowManaged

    func testAllowManagedOffClearsEverything() {
        let r = NetworkFilter.effective(entry: entry { $0.allowManaged = false },
                                        addresses: ["10.0.0.5/24"],
                                        routes: ["10.0.0.0/24", "8.8.8.0/24 via 10.0.0.1"])
        XCTAssertTrue(r.addresses.isEmpty && r.routes.isEmpty)
    }

    // MARK: allowGlobal

    func testAllowGlobalOffFiltersGlobalSpaceOnly() {
        let r = NetworkFilter.effective(entry: entry(),
                                        addresses: ["10.0.0.5/24", "8.8.8.8/32"],
                                        routes: ["10.0.0.0/24", "8.8.8.0/24 via 10.0.0.1"])
        XCTAssertEqual(r.addresses, ["10.0.0.5/24"])
        XCTAssertEqual(r.routes, ["10.0.0.0/24"])
    }

    func testAllowGlobalOnKeepsGlobal() {
        let r = NetworkFilter.effective(entry: entry { $0.allowGlobal = true },
                                        addresses: ["8.8.8.8/32"],
                                        routes: ["8.8.8.0/24 via 10.0.0.1"])
        XCTAssertEqual(r.addresses, ["8.8.8.8/32"])
        XCTAssertEqual(r.routes, ["8.8.8.0/24 via 10.0.0.1"])
    }

    func testNonGlobalV4Classes() {
        // CGNAT/环回/链路本地/组播 均视为非公网
        for cidr in ["100.64.0.1/10", "127.0.0.1/8", "169.254.1.1/16", "224.0.0.1/4"] {
            XCTAssertFalse(NetworkFilter.isGlobal(cidr), cidr)
        }
        for cidr in ["1.1.1.1/32", "172.32.0.1/12", "192.169.0.1/16"] {
            XCTAssertTrue(NetworkFilter.isGlobal(cidr), cidr)
        }
    }

    func testNonGlobalV6Classes() {
        for cidr in ["fd00::1/8", "fe80::1/10", "::1/128", "ff02::1/8"] {
            XCTAssertFalse(NetworkFilter.isGlobal(cidr), cidr)
        }
        XCTAssertTrue(NetworkFilter.isGlobal("2001:db8::1/64"))
    }

    // MARK: allowDefault

    func testAllowDefaultOffFiltersOnlyDefault() {
        let r = NetworkFilter.effective(entry: entry(),
                                        addresses: ["10.0.0.5/24"],
                                        routes: ["0.0.0.0/0", "::/0 via fd00::1",
                                                 "10.0.0.0/24", "172.16.1.0/24 via 10.0.0.1"])
        XCTAssertEqual(r.routes, ["10.0.0.0/24", "172.16.1.0/24 via 10.0.0.1"])
        XCTAssertEqual(r.addresses, ["10.0.0.5/24"])
    }

    func testAllowDefaultOnKeepsDefault() {
        let r = NetworkFilter.effective(entry: entry { $0.allowDefault = true },
                                        addresses: [], routes: ["0.0.0.0/0"])
        XCTAssertEqual(r.routes, ["0.0.0.0/0"])
    }

    // MARK: routesDisabled（target+via 全等）

    func testDisabledRouteMatchesViaAndNormalization() {
        var e = entry()
        e.routesDisabled = [
            DisabledRoute(target: "172.16.1.0/24", via: "10.0.0.1"),
            DisabledRoute(target: "10.9.0.0/16", via: nil),
        ]
        let r = NetworkFilter.effective(entry: e, addresses: [],
                                        routes: ["172.16.1.0/24 via 10.0.0.1",   // 命中：via 全等
                                                 "172.16.1.0/24",                  // 直连，不命中
                                                 "10.9.3.4/16",                    // 规范化后命中（主机位归零）
                                                 "10.0.0.0/24"])
        XCTAssertEqual(r.routes, ["172.16.1.0/24", "10.0.0.0/24"])
    }

    func testControllerChangedRouteKeyReenables() {
        // 控制器改 via 即视为新条目，自动恢复启用
        var e = entry()
        e.routesDisabled = [DisabledRoute(target: "10.0.0.0/24", via: "10.0.0.99")]
        let r = NetworkFilter.effective(entry: e, addresses: [], routes: ["10.0.0.0/24 via 10.0.0.1"])
        XCTAssertEqual(r.routes, ["10.0.0.0/24 via 10.0.0.1"])
    }

    // MARK: 本段网段判定（UI 不可停用）

    func testIsOwnSubnet() {
        let addrs = ["10.0.0.5/24", "fd00::abcd:1/64"]
        XCTAssertTrue(NetworkFilter.isOwnSubnet("10.0.0.0/24", addresses: addrs))
        XCTAssertTrue(NetworkFilter.isOwnSubnet("10.0.0.7/24 via 10.0.0.1", addresses: addrs))  // 主机位归零后同网段
        XCTAssertTrue(NetworkFilter.isOwnSubnet("fd00:0:0:0::/64", addresses: addrs))
        XCTAssertFalse(NetworkFilter.isOwnSubnet("10.0.1.0/24", addresses: addrs))
        XCTAssertFalse(NetworkFilter.isOwnSubnet("172.16.0.0/24", addresses: addrs))
    }

    func testIsDefaultVariants() {
        XCTAssertTrue(NetworkFilter.isDefault("0.0.0.0/0"))
        XCTAssertTrue(NetworkFilter.isDefault("0.0.0.0/0 via 10.0.0.1"))
        XCTAssertTrue(NetworkFilter.isDefault("::/0"))
        XCTAssertTrue(NetworkFilter.isDefault("::/0 via fd00::1"))
        XCTAssertFalse(NetworkFilter.isDefault("0.0.0.0/1"))
    }
}
