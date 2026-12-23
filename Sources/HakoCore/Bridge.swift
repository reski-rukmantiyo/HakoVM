import Foundation

// `--net bridged:IFACE`: the guest is a host on the Mac's LAN. hako takes its
// address with DHCP on the guest's behalf (or uses `--ip`), and lets out only
// frames from the guest's own MAC and address.

/// A host address with its prefix, as `--ip 192.168.1.50/24` takes it.
public struct IPv4Host: Equatable, Sendable, CustomStringConvertible {
    public let address: UInt32
    public let prefix: Int

    public init(address: UInt32, prefix: Int) { self.address = address; self.prefix = prefix }

    public static func parse(_ text: String) throws -> IPv4Host {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let p = Int(parts[1]), (8...30).contains(p), let a = IPv4Subnet.address(String(parts[0])) else {
            throw HakoError("invalid --ip '\(text)': use a.b.c.d/p, e.g. 192.168.1.50/24")
        }
        let h = IPv4Host(address: a, prefix: p)
        guard a != h.subnet.network, a != h.subnet.broadcast else {
            throw HakoError("invalid --ip '\(text)': that is the network or broadcast address of \(h.subnet)")
        }
        return h
    }

    public var subnet: IPv4Subnet { IPv4Subnet(network: address, prefix: prefix) }
    public var description: String { "\(IPv4Subnet.format(address))/\(prefix)" }

    /// Checks that `gateway` is a host on this address's subnet.
    public func checkGateway(_ gateway: UInt32) throws {
        guard IPv4Subnet(network: gateway, prefix: prefix).network == subnet.network, gateway != address,
              gateway != subnet.network, gateway != subnet.broadcast else {
            throw HakoError("--gateway \(IPv4Subnet.format(gateway)) is not another host on \(subnet)")
        }
    }
}

/// What a bridged guest may send onto the LAN: IPv4 and ARP from the MAC vmnet
/// gave the interface and the address DHCP leased (or `--ip`), nothing else.
/// Until it has an address, it sends nothing. IPv6 is dropped: with the MAC as
/// its only check, a guest could advertise itself as the LAN's router. DHCP is
/// dropped too: hako does it for the guest, and a guest speaking it could act as
/// a DHCP server, release hako's lease, or drain the pool.
public enum BridgeFilter {
    public static func allowsOutbound(_ frame: [UInt8], mac: MACAddress48, ip: UInt32?) -> Bool {
        guard let eth = EthernetFrame(frame), eth.src == mac, let ip else { return false }
        switch eth.type {
        case EtherType.arp:
            guard let arp = ARPPacket(eth.payload) else { return false }
            return arp.senderMAC == mac && arp.senderIP == ip
        case EtherType.ipv4:
            guard let p = IPv4Packet(eth.payload), p.src == ip else { return false }
            if p.proto == IPProto.udp {
                // A fragment has no port to check.
                guard !p.isFragment, let u = UDPDatagram(p.payload) else { return false }
                let dhcp: Set<UInt16> = [DHCP.serverPort, DHCP.clientPort]
                if dhcp.contains(u.srcPort) || dhcp.contains(u.dstPort) { return false }
            }
            return true
        default:
            return false
        }
    }
}

/// A DHCPv4 client exchange, built and parsed without sockets: the frames go
/// through the bridge with the guest's MAC.
public enum DHCP {
    public static let clientPort: UInt16 = 68
    public static let serverPort: UInt16 = 67
    static let cookie: UInt32 = 0x6382_5363

    public enum MessageType: UInt8, Sendable { case discover = 1, offer = 2, request = 3, decline = 4, ack = 5, nak = 6, release = 7 }

    public struct Lease: Equatable, Sendable {
        public let address: UInt32
        public let prefix: Int
        public let router: UInt32?
        public let dns: [UInt32]
        public let seconds: UInt32
        public let server: UInt32

        public init(address: UInt32, prefix: Int, router: UInt32?, dns: [UInt32], seconds: UInt32, server: UInt32) {
            self.address = address; self.prefix = prefix; self.router = router; self.dns = dns; self.seconds = seconds; self.server = server
        }

        /// The lease if its address is a usable host address, with a router that is
        /// not another host on its subnet and DNS servers that are not unicast dropped.
        public func validated() -> Lease? {
            guard (8...30).contains(prefix), Self.unicast(address) else { return nil }
            let host = IPv4Host(address: address, prefix: prefix)
            guard address != host.subnet.network, address != host.subnet.broadcast else { return nil }
            let r = router.flatMap { (try? host.checkGateway($0)) != nil ? $0 : nil }
            // No lease time (option 51) is read as an hour, so the lease is still renewed and can run out.
            return Lease(address: address, prefix: prefix, router: r, dns: dns.filter(Self.unicast), seconds: seconds == 0 ? 3600 : seconds, server: server)
        }

        static func unicast(_ a: UInt32) -> Bool {
            a >> 24 != 0 && a >> 24 != 127 && a >> 28 < 14
        }
    }

    public struct Reply: Equatable, Sendable {
        public let type: MessageType
        public let xid: UInt32
        /// yiaddr with the options that matter; the address is 0 on a NAK.
        public let lease: Lease
    }

    /// A broadcast DHCP frame from `mac`. `requested` and `server` go in options 50
    /// and 54 (SELECTING); `client` is ciaddr (RENEWING). The source IP is
    /// `client`, or 0.0.0.0.
    public static func frame(_ type: MessageType, xid: UInt32, mac: MACAddress48, requested: UInt32? = nil,
                             server: UInt32? = nil, client: UInt32 = 0, hostname: String? = nil) -> [UInt8] {
        var b: [UInt8] = [1, 1, 6, 0]
        b.put32(xid); b.put16(0); b.put16(client == 0 ? 0x8000 : 0)  // ask for a broadcast reply until we have an address
        b.put32(client); b.put32(0); b.put32(0); b.put32(0)
        b += mac.bytes + [UInt8](repeating: 0, count: 10)
        b += [UInt8](repeating: 0, count: 192)
        b.put32(cookie)
        b += [53, 1, type.rawValue]
        b += [61, 7, 1] + mac.bytes
        if let requested { b += [50, 4]; b.put32(requested) }
        if let server { b += [54, 4]; b.put32(server) }
        if let h = hostname.map({ Array($0.utf8.prefix(63)) }), !h.isEmpty { b += [12, UInt8(h.count)] + h }
        b += [55, 4, 1, 3, 6, 51]
        b.append(255)
        let udp = UDPDatagram.build(src: client, dst: 0xffff_ffff, srcPort: clientPort, dstPort: serverPort, payload: b)
        let ip = IPv4Packet.build(src: client, dst: 0xffff_ffff, proto: IPProto.udp, payload: udp)
        return EthernetFrame.build(dst: .broadcast, src: mac, type: EtherType.ipv4, payload: ip)
    }

    /// A DHCP reply addressed to `mac`, or nil for any other frame.
    public static func reply(_ frame: [UInt8], mac: MACAddress48) -> Reply? {
        guard let eth = EthernetFrame(frame), eth.type == EtherType.ipv4, let ip = IPv4Packet(eth.payload), ip.proto == IPProto.udp,
              !ip.isFragment, let udp = UDPDatagram(ip.payload), udp.srcPort == serverPort, udp.dstPort == clientPort else { return nil }
        let b = udp.payload
        guard b.u8(0) == 2, b.u8(1) == 1, b.u8(2) == 6, let xid = b.u32(4), let yiaddr = b.u32(16),
              b.mac(28) == mac, b.u32(236) == cookie else { return nil }
        var type: MessageType?, mask: UInt32?, router: UInt32?, dns: [UInt32] = [], seconds: UInt32 = 0, server: UInt32 = ip.src
        var i = 240
        while let code = b.u8(i), code != 255 {
            if code == 0 { i += 1; continue }
            guard let len = b.u8(i + 1).map(Int.init), i + 2 + len <= b.count else { return nil }
            let v = i + 2
            switch code {
            case 53 where len == 1: type = MessageType(rawValue: b[v])
            case 1 where len == 4: mask = b.u32(v)
            case 3 where len >= 4: router = b.u32(v)
            case 6 where len >= 4: dns = stride(from: v, to: v + len - 3, by: 4).compactMap { b.u32($0) }.prefix(3).map { $0 }
            case 51 where len == 4: seconds = b.u32(v) ?? 0
            case 54 where len == 4: server = b.u32(v) ?? server
            default: break
            }
            i = v + len
        }
        guard let type else { return nil }
        var prefix = 24
        if let mask {
            let p = mask.nonzeroBitCount
            // A mask must be contiguous ones.
            guard mask == IPv4Subnet.mask(p) else { return nil }
            prefix = p
        }
        return Reply(type: type, xid: xid, lease: Lease(address: yiaddr, prefix: prefix, router: router, dns: dns, seconds: seconds, server: server))
    }
}
