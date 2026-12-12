import Foundation
import Testing
@testable import HakoCore

@Suite struct NetModeTests {
    @Test func parsesEveryModeToItsCanonicalText() throws {
        let cases: [(String, NetMode, String)] = [
            ("none", .none, "none"),
            ("nat", .nat("default"), "nat:default"),
            ("nat:default", .nat("default"), "nat:default"),
            ("nat:lab-1", .nat("lab-1"), "nat:lab-1"),
            ("host-only", .hostOnly, "host-only"),
            ("internal:db", .internal("db"), "internal:db"),
            ("egress:pypi", .egress("pypi"), "egress:pypi"),
            ("bridged:en0", .bridged("en0"), "bridged:en0"),
        ]
        for (text, mode, canonical) in cases {
            #expect(try NetMode.parse(text) == mode)
            #expect(mode.description == canonical)
            #expect(try NetMode.parse(canonical) == mode)
        }
    }

    @Test func rejectsMalformedModes() {
        for text in ["", "nat:", "nat:../x", "nat:a/b", "internal", "egress", "bridged", "none:x", "host-only:x", "NAT", "wifi", "nat:-x"] {
            #expect(throws: HakoError.self, "\(text)") { try NetMode.parse(text) }
        }
    }

    @Test func everyModeButBridgedIsBuilt() throws {
        for text in ["none", "nat", "nat:x", "host-only", "internal:x", "egress:p"] { try NetMode.parse(text).requireBuilt() }
        let bridged = try NetMode.parse("bridged:en0")
        #expect(throws: HakoError.self) { try bridged.requireBuilt() }
    }

    @Test func codesAsItsText() throws {
        let data = try JSONEncoder().encode(["n": NetMode.nat("lab")])
        #expect(String(decoding: data, as: UTF8.self) == #"{"n":"nat:lab"}"#)
        #expect(try JSONDecoder().decode([String: NetMode].self, from: Data(#"{"n":"nat"}"#.utf8))["n"] == .nat("default"))
        #expect(throws: (any Error).self) { try JSONDecoder().decode([String: NetMode].self, from: Data(#"{"n":"nat:../x"}"#.utf8)) }
    }

}

@Suite struct NetAllowListTests {
    @Test func parsesKindsAndNamedNatNetworks() throws {
        let a = try NetAllowList(["nat:mcp,internal", "egress", "nat"])
        #expect(a.kinds == [.nat, .internal, .egress] && a.natNetworks == ["mcp", "default"])
        #expect(try NetAllowList([]).isEmpty)
        for bad in ["host-only", "bridged", "bridged:en0", "none", "nat,bridged", "wifi", "nat:../x", "internal:../x", "egress:"] {
            #expect(throws: HakoError.self, "\(bad)") { try NetAllowList([bad]) }
        }
    }

    @Test func offlineUnlessAsked() throws {
        let a = try NetAllowList(["nat"])
        #expect(try a.resolve(net: nil, legacy: nil) == .none)
        #expect(try a.resolve(net: "none", legacy: nil) == .none)
        #expect(try a.resolve(net: nil, legacy: false) == .none)
    }

    @Test func plainNatMeansTheFirstAllowedNetwork() throws {
        #expect(try NetAllowList(["nat"]).resolve(net: "nat", legacy: nil) == .nat("default"))
        let confined = try NetAllowList(["nat:mcp"])
        #expect(try confined.resolve(net: "nat", legacy: nil) == .nat("mcp"))
        #expect(try confined.resolve(net: nil, legacy: true) == .nat("mcp"))
        #expect(try confined.resolve(net: "nat:mcp", legacy: nil) == .nat("mcp"))
        #expect(throws: HakoError.self) { try confined.resolve(net: "nat:default", legacy: nil) }
        #expect(throws: HakoError.self) { try confined.resolve(net: "nat:other", legacy: nil) }
    }

    @Test func bareKindAllowsAnyNameNamedOnlyThose() throws {
        let any = try NetAllowList(["internal", "egress"])
        #expect(try any.resolve(net: "internal:x", legacy: nil) == .internal("x"))
        #expect(try any.resolve(net: "egress:p", legacy: nil) == .egress("p"))
        let named = try NetAllowList(["internal:lab", "egress:pypi"])
        #expect(named.kinds == [.internal, .egress])
        #expect(named.allowed == ["internal:lab", "egress:pypi"])
        #expect(try named.resolve(net: "internal:lab", legacy: nil) == .internal("lab"))
        #expect(try named.resolve(net: "egress:pypi", legacy: nil) == .egress("pypi"))
        for asked in ["internal:other", "egress:other", "nat", "internal", "egress"] {
            #expect(throws: HakoError.self, "\(asked)") { try named.resolve(net: asked, legacy: nil) }
        }
    }

    @Test func refusals() throws {
        let all = try NetAllowList(["nat", "internal", "egress"])
        for asked in ["host-only", "bridged:en0", "wifi"] {
            #expect(throws: HakoError.self, "\(asked)") { try all.resolve(net: asked, legacy: nil) }
        }
        #expect(throws: HakoError.self) { try NetAllowList([]).resolve(net: "nat", legacy: nil) }
        #expect(throws: HakoError.self) { try all.resolve(net: "nat", legacy: true) }
    }
}

@Suite struct IPv4SubnetTests {
    @Test func parsesAndFormats() throws {
        let s = try IPv4Subnet.parse("192.168.100.0/24")
        #expect(s.description == "192.168.100.0/24")
        #expect(IPv4Subnet.format(s.gateway) == "192.168.100.1")
        #expect(IPv4Subnet.format(s.broadcast) == "192.168.100.255")
    }

    @Test func rejectsBadSubnets() {
        for t in ["192.168.100.1/24", "192.168.100.0", "192.168.100.0/8", "192.168.100.0/30", "300.1.1.0/24", "1.2.3/24", "a.b.c.d/24", "1.2.3.04x/24"] {
            #expect(throws: HakoError.self, "\(t)") { try IPv4Subnet.parse(t) }
        }
    }

    @Test func overlap() throws {
        let a = try IPv4Subnet.parse("10.0.0.0/16"), b = try IPv4Subnet.parse("10.0.5.0/24"), c = try IPv4Subnet.parse("10.1.0.0/24")
        #expect(a.overlaps(b) && b.overlaps(a))
        #expect(!a.overlaps(c) && !c.overlaps(b))
    }

    @Test func pickSkipsUsedSubnets() throws {
        #expect(try IPv4Subnet.pick(avoiding: []).description == "192.168.100.0/24")
        let used = [try IPv4Subnet.parse("192.168.100.0/24"), try IPv4Subnet.parse("192.168.101.0/25")]
        #expect(try IPv4Subnet.pick(avoiding: used).description == "192.168.102.0/24")
        #expect(throws: HakoError.self) { try IPv4Subnet.pick(avoiding: [try IPv4Subnet.parse("192.168.0.0/16")]) }
    }
}

@Suite struct AddressPoolTests {
    @Test func allocatesDistinctAddressesAndReusesReleasedOnes() throws {
        var pool = AddressPool(subnet: try IPv4Subnet.parse("10.9.0.0/24"))
        let a = try pool.allocate(lease: 1), b = try pool.allocate(lease: 2)
        #expect(IPv4Subnet.format(a) == "10.9.0.2" && IPv4Subnet.format(b) == "10.9.0.3")
        pool.release(lease: 1)
        #expect(pool.count == 1)
        #expect(try pool.allocate(lease: 3) == a)
    }

    @Test func refusesWhenFull() throws {
        var pool = AddressPool(subnet: try IPv4Subnet.parse("10.9.0.0/29"))   // .2 to .6
        for i in 0..<5 { _ = try pool.allocate(lease: i) }
        #expect(throws: HakoError.self) { try pool.allocate(lease: 99) }
    }
}
