import Foundation

// Ethernet, ARP, IPv4, UDP and TCP: parsing what a guest sends and building
// what the host answers. Frames come from a hostile guest: every read is
// bounds-checked and a parser returns nil on anything it does not expect.

/// A 48-bit Ethernet address.
public struct MACAddress48: Hashable, Sendable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init?(_ bytes: some Collection<UInt8>) {
        guard bytes.count == 6 else { return nil }
        self.bytes = Array(bytes)
    }

    public static let broadcast = MACAddress48([0xff, 0xff, 0xff, 0xff, 0xff, 0xff])!

    /// A locally administered unicast address: 02:68:6b ("hk") and the low 24 bits of `value`.
    public static func local(_ value: UInt32) -> MACAddress48 {
        MACAddress48([0x02, 0x68, 0x6b, UInt8(value >> 16 & 255), UInt8(value >> 8 & 255), UInt8(value & 255)])!
    }

    public var description: String { bytes.map { String(format: "%02x", $0) }.joined(separator: ":") }
}

/// Big-endian reads that return nil past the end.
extension Array where Element == UInt8 {
    func u8(_ i: Int) -> UInt8? { i >= 0 && i < count ? self[i] : nil }
    func u16(_ i: Int) -> UInt16? {
        guard i >= 0, i + 2 <= count else { return nil }
        return UInt16(self[i]) << 8 | UInt16(self[i + 1])
    }
    func u32(_ i: Int) -> UInt32? {
        guard i >= 0, i + 4 <= count else { return nil }
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }
    func mac(_ i: Int) -> MACAddress48? {
        guard i >= 0, i + 6 <= count else { return nil }
        return MACAddress48(self[i..<i + 6])
    }

    mutating func put16(_ v: UInt16) { append(UInt8(v >> 8)); append(UInt8(v & 255)) }
    mutating func put32(_ v: UInt32) { put16(UInt16(v >> 16)); put16(UInt16(v & 0xffff)) }
}

public enum EtherType {
    public static let ipv4: UInt16 = 0x0800
    public static let arp: UInt16 = 0x0806
}

public enum IPProto {
    public static let icmp: UInt8 = 1
    public static let tcp: UInt8 = 6
    public static let udp: UInt8 = 17
}

public struct EthernetFrame: Sendable {
    public let dst: MACAddress48
    public let src: MACAddress48
    public let type: UInt16
    public let payload: [UInt8]

    public static let headerSize = 14

    public init?(_ b: [UInt8]) {
        guard let dst = b.mac(0), let src = b.mac(6), let type = b.u16(12) else { return nil }
        self.dst = dst; self.src = src; self.type = type
        payload = Array(b[Self.headerSize...])
    }

    public static func build(dst: MACAddress48, src: MACAddress48, type: UInt16, payload: [UInt8]) -> [UInt8] {
        var b = dst.bytes + src.bytes
        b.put16(type)
        return b + payload
    }
}

/// ARP for IPv4 over Ethernet; other hardware or protocol types do not parse.
public struct ARPPacket: Equatable, Sendable {
    public static let request: UInt16 = 1
    public static let reply: UInt16 = 2

    public let op: UInt16
    public let senderMAC: MACAddress48
    public let senderIP: UInt32
    public let targetMAC: MACAddress48
    public let targetIP: UInt32

    public init(op: UInt16, senderMAC: MACAddress48, senderIP: UInt32, targetMAC: MACAddress48, targetIP: UInt32) {
        self.op = op; self.senderMAC = senderMAC; self.senderIP = senderIP; self.targetMAC = targetMAC; self.targetIP = targetIP
    }

    public init?(_ b: [UInt8]) {
        guard b.u16(0) == 1, b.u16(2) == EtherType.ipv4, b.u8(4) == 6, b.u8(5) == 4, let op = b.u16(6),
              let sha = b.mac(8), let spa = b.u32(14), let tha = b.mac(18), let tpa = b.u32(24) else { return nil }
        self.init(op: op, senderMAC: sha, senderIP: spa, targetMAC: tha, targetIP: tpa)
    }

    public var bytes: [UInt8] {
        var b: [UInt8] = []
        b.put16(1); b.put16(EtherType.ipv4); b.append(6); b.append(4); b.put16(op)
        b += senderMAC.bytes; b.put32(senderIP); b += targetMAC.bytes; b.put32(targetIP)
        return b
    }
}

public struct IPv4Packet: Sendable {
    public let src: UInt32
    public let dst: UInt32
    public let proto: UInt8
    public let ttl: UInt8
    /// More-fragments set or a non-zero offset.
    public let isFragment: Bool
    public let payload: [UInt8]

    public init?(_ b: [UInt8]) {
        guard let vihl = b.u8(0), vihl >> 4 == 4 else { return nil }
        let ihl = Int(vihl & 0x0f) * 4
        guard ihl >= 20, let total = b.u16(2).map(Int.init), total >= ihl, total <= b.count,
              let frag = b.u16(6), let ttl = b.u8(8), let proto = b.u8(9), let src = b.u32(12), let dst = b.u32(16) else { return nil }
        self.src = src; self.dst = dst; self.proto = proto; self.ttl = ttl
        isFragment = frag & 0x2000 != 0 || frag & 0x1fff != 0
        payload = Array(b[ihl..<total])
    }

    public static func build(src: UInt32, dst: UInt32, proto: UInt8, payload: [UInt8], id: UInt16 = 0, ttl: UInt8 = 64) -> [UInt8] {
        var h: [UInt8] = [0x45, 0]
        h.put16(UInt16(20 + payload.count)); h.put16(id); h.put16(0x4000)  // don't fragment
        h.append(ttl); h.append(proto); h.put16(0); h.put32(src); h.put32(dst)
        let sum = Checksum.finish(Checksum.add(h))
        h[10] = UInt8(sum >> 8); h[11] = UInt8(sum & 255)
        return h + payload
    }
}

public enum Checksum {
    /// The one's-complement sum of `b` as 16-bit words, added to `sum`.
    public static func add(_ b: [UInt8], to sum: UInt32 = 0) -> UInt32 {
        var s = sum
        var i = 0
        while i + 1 < b.count { s &+= UInt32(b[i]) << 8 | UInt32(b[i + 1]); i += 2 }
        if i < b.count { s &+= UInt32(b[i]) << 8 }
        return s
    }

    public static func finish(_ sum: UInt32) -> UInt16 {
        var s = sum
        while s >> 16 != 0 { s = (s & 0xffff) &+ (s >> 16) }
        return ~UInt16(s)
    }

    /// The pseudo-header sum TCP and UDP checksums start from.
    public static func pseudo(src: UInt32, dst: UInt32, proto: UInt8, length: Int) -> UInt32 {
        var b: [UInt8] = []
        b.put32(src); b.put32(dst); b.append(0); b.append(proto); b.put16(UInt16(length))
        return add(b)
    }
}

public struct UDPDatagram: Sendable {
    public let srcPort: UInt16
    public let dstPort: UInt16
    public let payload: [UInt8]

    public init?(_ b: [UInt8]) {
        guard let sp = b.u16(0), let dp = b.u16(2), let len = b.u16(4).map(Int.init), len >= 8, len <= b.count else { return nil }
        srcPort = sp; dstPort = dp
        payload = Array(b[8..<len])
    }

    public static func build(src: UInt32, dst: UInt32, srcPort: UInt16, dstPort: UInt16, payload: [UInt8]) -> [UInt8] {
        var u: [UInt8] = []
        u.put16(srcPort); u.put16(dstPort); u.put16(UInt16(8 + payload.count)); u.put16(0)
        u += payload
        var sum = Checksum.finish(Checksum.add(u, to: Checksum.pseudo(src: src, dst: dst, proto: IPProto.udp, length: u.count)))
        if sum == 0 { sum = 0xffff }
        u[6] = UInt8(sum >> 8); u[7] = UInt8(sum & 255)
        return u
    }
}

public struct TCPFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let fin = TCPFlags(rawValue: 0x01)
    public static let syn = TCPFlags(rawValue: 0x02)
    public static let rst = TCPFlags(rawValue: 0x04)
    public static let psh = TCPFlags(rawValue: 0x08)
    public static let ack = TCPFlags(rawValue: 0x10)
}

public struct TCPSegment: Equatable, Sendable {
    public var srcPort: UInt16
    public var dstPort: UInt16
    public var seq: UInt32
    public var ack: UInt32
    public var flags: TCPFlags
    public var window: UInt16
    /// The MSS option, sent on a SYN.
    public var mss: UInt16?
    public var payload: [UInt8]

    public init(srcPort: UInt16, dstPort: UInt16, seq: UInt32, ack: UInt32, flags: TCPFlags, window: UInt16, mss: UInt16? = nil, payload: [UInt8] = []) {
        self.srcPort = srcPort; self.dstPort = dstPort; self.seq = seq; self.ack = ack
        self.flags = flags; self.window = window; self.mss = mss; self.payload = payload
    }

    public init?(_ b: [UInt8]) {
        guard let sp = b.u16(0), let dp = b.u16(2), let seq = b.u32(4), let ack = b.u32(8), let off = b.u8(12),
              let fl = b.u8(13), let win = b.u16(14) else { return nil }
        let hlen = Int(off >> 4) * 4
        guard hlen >= 20, hlen <= b.count else { return nil }
        var mss: UInt16? = nil
        var i = 20
        while i < hlen {
            let kind = b[i]
            if kind == 0 { break }
            if kind == 1 { i += 1; continue }
            guard let len = b.u8(i + 1).map(Int.init), len >= 2, i + len <= hlen else { break }
            if kind == 2, len == 4 { mss = b.u16(i + 2) }
            i += len
        }
        self.init(srcPort: sp, dstPort: dp, seq: seq, ack: ack, flags: TCPFlags(rawValue: fl & 0x3f), window: win, mss: mss,
                  payload: Array(b[hlen...]))
    }

    /// The sequence space the segment takes: its data, plus one each for SYN and FIN.
    public var length: UInt32 {
        UInt32(payload.count) + (flags.contains(.syn) ? 1 : 0) + (flags.contains(.fin) ? 1 : 0)
    }

    public func build(src: UInt32, dst: UInt32) -> [UInt8] {
        let opts: [UInt8] = mss.map { [2, 4, UInt8($0 >> 8), UInt8($0 & 255)] } ?? []
        var t: [UInt8] = []
        t.put16(srcPort); t.put16(dstPort); t.put32(seq); t.put32(ack)
        t.append(UInt8((20 + opts.count) / 4) << 4); t.append(flags.rawValue); t.put16(window)
        t.put16(0); t.put16(0)
        t += opts; t += payload
        let sum = Checksum.finish(Checksum.add(t, to: Checksum.pseudo(src: src, dst: dst, proto: IPProto.tcp, length: t.count)))
        t[16] = UInt8(sum >> 8); t[17] = UInt8(sum & 255)
        return t
    }
}

/// Sequence-number comparison modulo 2^32.
public enum Seq {
    public static func lt(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) < 0 }
    public static func le(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) <= 0 }
    public static func gt(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) > 0 }
}
