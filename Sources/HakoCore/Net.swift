import Foundation

/// What a guest's network interface is connected to. Parsed from `--net` and
/// the MCP `net` argument; its `description` is the canonical text shown by
/// `hako ps` and stored in holder metadata.
public enum NetMode: Equatable, Hashable, Sendable {
    /// No network device.
    case none
    /// A vmnet shared-mode network held by a `_net-hold` process, shared by every VM that names it.
    case nat(String)
    /// A vmnet host-mode network of the VM's own.
    case hostOnly
    case `internal`(String)
    case egress(String)
    case bridged(String)

    public enum Kind: String, CaseIterable, Sendable {
        case none, nat, hostOnly = "host-only", `internal`, egress, bridged
    }

    public static let defaultNatName = "default"

    public var kind: Kind {
        switch self {
        case .none: .none
        case .nat: .nat
        case .hostOnly: .hostOnly
        case .internal: .internal
        case .egress: .egress
        case .bridged: .bridged
        }
    }

    /// Modes hako can boot today. The others parse, so that the error names them.
    public var isBuilt: Bool { kind != .bridged }

    /// `none`, `nat`, `nat:NAME`, `host-only`, `internal:NAME`, `egress:PROFILE`, `bridged:IFACE`.
    public static func parse(_ text: String) throws -> NetMode {
        let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let head = parts[0], arg = parts.count > 1 ? parts[1] : nil
        func named(_ what: String) throws -> String {
            guard let arg else { throw HakoError("--net \(head) needs a \(what): \(head):\(what.uppercased())") }
            try NetName.validate(arg)
            return arg
        }
        switch head {
        case "none" where arg == nil: return .none
        case "host-only" where arg == nil: return .hostOnly
        case "nat": return .nat(arg == nil ? defaultNatName : try named("name"))
        case "internal": return .internal(try named("name"))
        case "egress": return .egress(try named("profile"))
        case "bridged": return .bridged(try named("interface"))
        default:
            throw HakoError("unknown network mode '\(text)': use none, nat, nat:NAME, host-only, internal:NAME, egress:PROFILE or bridged:IFACE")
        }
    }

    /// Throws unless hako can boot this mode yet.
    public func requireBuilt() throws {
        guard isBuilt else { throw HakoError("network mode \(description) is not available in this version of hako") }
    }
}

extension NetMode: CustomStringConvertible {
    public var description: String {
        switch self {
        case .none: "none"
        case .nat(let n): "nat:\(n)"
        case .hostOnly: "host-only"
        case .internal(let n): "internal:\(n)"
        case .egress(let p): "egress:\(p)"
        case .bridged(let i): "bridged:\(i)"
        }
    }
}

extension NetMode: Codable {
    public init(from decoder: Decoder) throws { self = try NetMode.parse(try decoder.singleValueContainer().decode(String.self)) }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(description)
    }
}

/// What `hako mcp --allow-net` lets a tool call ask for. `nat` allows `nat:default`;
/// `nat:NAME` allows that network only, so the operator can keep model-driven VMs
/// off the network the CLI's own VMs share. `internal` and `egress` allow any
/// internal network or egress profile; `internal:NAME` and `egress:PROFILE` allow
/// only the ones named. `host-only` and `bridged` reach the Mac or the LAN and
/// are never allowed.
public struct NetAllowList: Equatable, Sendable {
    /// In the order given. A call asking for plain `nat` gets the first.
    public private(set) var natNetworks: [String] = []
    /// Kinds allowed with any name.
    public private(set) var anyName: Set<NetMode.Kind> = []
    /// Names allowed per kind, for `internal:NAME` and `egress:PROFILE`.
    public private(set) var names: [NetMode.Kind: Set<String>] = [:]

    public init(_ items: [String]) throws {
        for item in items.flatMap({ $0.split(separator: ",") }).map({ $0.trimmingCharacters(in: .whitespaces) }) where !item.isEmpty {
            if let k = NetMode.Kind(rawValue: item), [.internal, .egress].contains(k) {
                anyName.insert(k)
                continue
            }
            switch try? NetMode.parse(item) {
            case .nat(let name):
                if !natNetworks.contains(name) { natNetworks.append(name) }
            case .internal(let name): names[.internal, default: []].insert(name)
            case .egress(let name): names[.egress, default: []].insert(name)
            default:
                throw HakoError("--allow-net takes nat, nat:NAME, internal, internal:NAME, egress or egress:PROFILE, not '\(item)'")
            }
        }
    }

    public var kinds: Set<NetMode.Kind> {
        anyName.union(names.keys).union(natNetworks.isEmpty ? [] : [.nat])
    }

    public var isEmpty: Bool { kinds.isEmpty }

    /// The modes in the list, as `--allow-net` would take them.
    public var allowed: [String] {
        natNetworks.map { "nat:\($0)" }
            + [NetMode.Kind.internal, .egress].flatMap { k in
                anyName.contains(k) ? [k.rawValue] : (names[k] ?? []).sorted().map { "\(k.rawValue):\($0)" }
            }
    }

    /// The network a tool call gets: `none` unless it asks (`net`, or the older
    /// `network: true`, which means plain `nat`), and only what the list allows.
    public func resolve(net text: String?, legacy: Bool?) throws -> NetMode {
        if text != nil && legacy != nil { throw HakoError("pass net or network, not both") }
        let asked = text ?? (legacy == true ? "nat" : "none")
        if asked == "nat" {
            guard let first = natNetworks.first else {
                throw HakoError("network mode nat refused: the server was started without --allow-net nat")
            }
            return .nat(first)
        }
        let mode = try NetMode.parse(asked)
        switch mode {
        case .none: return mode
        case .hostOnly, .bridged: throw HakoError("network mode \(mode) is never available to MCP clients")
        case .nat(let name):
            guard natNetworks.contains(name) else {
                throw HakoError("network mode \(mode) refused: the server was started without --allow-net \(mode)")
            }
        case .internal(let name), .egress(let name):
            guard anyName.contains(mode.kind) || names[mode.kind]?.contains(name) == true else {
                throw HakoError("network mode \(mode) refused: the server was started without --allow-net \(mode.kind.rawValue) or \(mode)")
            }
        }
        try mode.requireBuilt()
        return mode
    }
}

/// Network names follow the commit-name rule: one path segment of `[A-Za-z0-9._-]`.
public enum NetName {
    public static func validate(_ name: String) throws {
        do { try CommitName.validate(name) } catch {
            throw HakoError("invalid network name '\(name)': use [A-Za-z0-9._-], max 64 chars, no leading dot or dash")
        }
    }
}

/// An IPv4 subnet such as 192.168.100.0/24. The address is kept with its host bits cleared.
public struct IPv4Subnet: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let network: UInt32
    public let prefix: Int

    public init(network: UInt32, prefix: Int) {
        self.prefix = prefix
        self.network = network & Self.mask(prefix)
    }

    static func mask(_ prefix: Int) -> UInt32 { prefix == 0 ? 0 : ~UInt32(0) << UInt32(32 - prefix) }

    /// `a.b.c.d/p`. Host bits must be zero, and the prefix between 16 and 29: a
    /// network needs a gateway, a broadcast and room for VMs.
    public static func parse(_ text: String) throws -> IPv4Subnet {
        let parts = text.split(separator: "/")
        guard parts.count == 2, let p = Int(parts[1]), (16...29).contains(p), let a = IPv4Subnet.address(String(parts[0])) else {
            throw HakoError("invalid subnet '\(text)': use a.b.c.d/p with p between 16 and 29")
        }
        let s = IPv4Subnet(network: a, prefix: p)
        guard s.network == a else { throw HakoError("invalid subnet '\(text)': host bits are set; did you mean \(s)?") }
        return s
    }

    public static func address(_ text: String) -> UInt32? {
        let o = text.split(separator: ".", omittingEmptySubsequences: false)
        guard o.count == 4 else { return nil }
        var v: UInt32 = 0
        for part in o {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), let n = UInt32(part), n <= 255 else { return nil }
            v = v << 8 | n
        }
        return v
    }

    public static func format(_ a: UInt32) -> String { "\(a >> 24).\(a >> 16 & 255).\(a >> 8 & 255).\(a & 255)" }

    public var description: String { "\(Self.format(network))/\(prefix)" }
    /// The first host address. vmnet puts the Mac's side of the network there.
    public var gateway: UInt32 { network + 1 }
    public var broadcast: UInt32 { network | ~Self.mask(prefix) }

    public func overlaps(_ other: IPv4Subnet) -> Bool {
        let m = Self.mask(min(prefix, other.prefix))
        return network & m == other.network & m
    }

    /// The first /24 from 192.168.100.0 to 192.168.127.0 that overlaps none of `used`. vmnet gives
    /// host-mode networks 192.168.128.0 and up.
    public static func pick(avoiding used: [IPv4Subnet]) throws -> IPv4Subnet {
        for third in UInt32(100)...127 {
            let s = IPv4Subnet(network: 192 << 24 | 168 << 16 | third << 8, prefix: 24)
            if !used.contains(where: { $0.overlaps(s) }) { return s }
        }
        throw HakoError("no free subnet left in 192.168.100.0-192.168.127.0; remove a network or pass --subnet")
    }
}

/// Hands out guest addresses on one subnet: the lowest free one after the gateway.
/// Each address belongs to one lease until it is released.
public struct AddressPool: Sendable {
    public let subnet: IPv4Subnet
    private var leases: [Int: UInt32] = [:]

    public init(subnet: IPv4Subnet) { self.subnet = subnet }

    public var count: Int { leases.count }

    public mutating func allocate(lease: Int) throws -> UInt32 {
        precondition(leases[lease] == nil, "lease \(lease) already holds an address")
        let taken = Set(leases.values)
        var a = subnet.gateway + 1
        while a < subnet.broadcast {
            if !taken.contains(a) { leases[lease] = a; return a }
            a += 1
        }
        throw HakoError("network \(subnet) has no free address")
    }

    public mutating func release(lease: Int) { leases[lease] = nil }
}
