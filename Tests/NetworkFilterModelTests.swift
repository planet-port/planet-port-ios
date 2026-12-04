import XCTest
@testable import PlanetPort

/// NetworkEntry 四设置字段与旧数据迁移（routeViaZeroTier → allowDefault）
final class NetworkFilterModelTests: XCTestCase {

    func testLegacyRouteViaMigratesToAllowDefault() throws {
        let json = """
        {"networkId":"8056c2e21c000001","networkName":"n","lastActivated":true,
         "routeViaZeroTier":true,"dnsMode":"network","customDns":[]}
        """.data(using: .utf8)!
        let entry = try JSONDecoder().decode(NetworkEntry.self, from: json)
        XCTAssertTrue(entry.allowDefault)
        XCTAssertTrue(entry.allowManaged)   // 官方默认 true
        XCTAssertFalse(entry.allowGlobal)   // 官方默认 false
        XCTAssertTrue(entry.routesDisabled.isEmpty)
    }

    func testMissingFieldsFallBackToOfficialDefaults() throws {
        let json = """
        {"networkId":"8056c2e21c000001","networkName":"n","lastActivated":false,
         "dnsMode":"none","customDns":[]}
        """.data(using: .utf8)!
        let entry = try JSONDecoder().decode(NetworkEntry.self, from: json)
        XCTAssertFalse(entry.allowDefault)
        XCTAssertTrue(entry.allowManaged)
        XCTAssertFalse(entry.allowGlobal)
    }

    func testRoundTripKeepsFourSettings() throws {
        var entry = NetworkEntry(networkId: "8056c2e21c000001", networkName: "n",
                                 lastActivated: false, allowManaged: true,
                                 allowGlobal: true, allowDefault: true,
                                 dnsMode: .custom, customDns: ["1.1.1.1"])
        entry.routesDisabled = [DisabledRoute(target: "10.0.0.0/24", via: "10.0.0.1")]
        let data = try JSONEncoder().encode(entry)
        let back = try JSONDecoder().decode(NetworkEntry.self, from: data)
        XCTAssertEqual(back, entry)
    }
}
