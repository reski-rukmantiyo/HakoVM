import Foundation

// The rules of an `egress:PROFILE` network: which names DNS answers, which
// addresses a connection may reach, and the SNI check on TLS. The gateway that
// applies them runs in the VM's process; everything it reads from the guest is
// hostile.

/// `~/.hako/egress/PROFILE.json`: `{"hosts": ["pypi.org", "*.pythonhosted.org"]}`.
/// A name matches an entry exactly; `*.example.com` matches every name below
/// `example.com`, not `example.com` itself.
///
/// Without TLS the gateway cannot see which site a connection is for: plain HTTP
/// to a listed name's address can carry any `Host` header, so on a shared CDN
/// address it reaches every site there. `"tlsOnly": true` refuses connections
/// that do not start with a TLS ClientHello.
///
/// A listed name that resolves to a private, VPN or CGNAT address is refused,
/// since split-horizon DNS or a wildcard zone the guest controls could point it at
/// the LAN or an intranet. `"allowPrivate": true` lets such addresses through.
public struct EgressProfile: Codable, Equatable, Sendable {
    public let hosts: [String]
    public let tlsOnly: Bool
    public let allowPrivate: Bool

    public init(hosts: [String], tlsOnly: Bool = false, allowPrivate: Bool = false) throws {
        self.hosts = try hosts.map(Self.normalizePattern)
        self.tlsOnly = tlsOnly
        self.allowPrivate = allowPrivate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(hosts: try c.decode([String].self, forKey: .hosts),
                      tlsOnly: try c.decodeIfPresent(Bool.self, forKey: .tlsOnly) ?? false,
                      allowPrivate: try c.decodeIfPresent(Bool.self, forKey: .allowPrivate) ?? false)
    }

    public static func parse(_ data: Data) throws -> EgressProfile {
        do { return try JSONDecoder().decode(EgressProfile.self, from: data) } catch let e as HakoError { throw e } catch {
            throw HakoError("an egress profile is a JSON object {\"hosts\": [\"example.com\", \"*.example.org\"], \"tlsOnly\": false, \"allowPrivate\": false}")
        }
    }

    static func normalizePattern(_ p: String) throws -> String {
        let wildcard = p.hasPrefix("*.")
        guard let name = DNSName.normalize(wildcard ? String(p.dropFirst(2)) : p), name.contains(".") || !wildcard else {
            throw HakoError("invalid host '\(p)' in egress profile: use a name like example.com or *.example.com")
        }
        return wildcard ? "*." + name : name
    }

    public func allows(_ name: String) -> Bool {
        guard let n = DNSName.normalize(name) else { return false }
        return hosts.contains { h in h.hasPrefix("*.") ? n.hasSuffix(String(h.dropFirst(1))) : n == h }
    }
}

public enum DNSName {
    /// Lower case without the trailing dot, or nil for anything that is not a plain host name.
    public static func normalize(_ s: String) -> String? {
        var n = s.lowercased()
        if n.hasSuffix(".") { n.removeLast() }
        guard !n.isEmpty, n.utf8.count <= 253 else { return nil }
        for label in n.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.utf8.count),
                  label.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d || $0 == 0x5f }) else { return nil }
        }
        return n
    }
}

/// Addresses no egress connection may reach (FR-22), whatever DNS said.
public enum EgressAddressPolicy {
    static let alwaysBlocked: [(UInt32, Int, String)] = [
        (0x0000_0000, 8, "this-network address"),
        (0x7f00_0000, 8, "loopback"),
        (0xa9fe_0000, 16, "link-local"),
        (0xe000_0000, 4, "multicast"),
        (0xf000_0000, 4, "reserved"),
    ]

    /// RFC 1918, CGNAT (Tailscale and other VPNs) and IETF protocol assignments.
    static let privateRanges: [(UInt32, Int)] = [
        (0x0a00_0000, 8), (0xac10_0000, 12), (0xc0a8_0000, 16), (0x6440_0000, 10), (0xc000_0000, 24),
    ]

    /// Why `ip` is refused, or nil. `hostAddresses` are the Mac's interface addresses,
    /// `vmnetSubnets` the subnets of its live vmnet bridges (every NAT or host-only network
    /// that has VMs on it has one).
    public static func refusal(_ ip: UInt32, hostAddresses: Set<UInt32>, vmnetSubnets: [IPv4Subnet], allowPrivate: Bool = false) -> String? {
        if hostAddresses.contains(ip) { return "an address of this Mac" }
        for (net, prefix, why) in alwaysBlocked where IPv4Subnet(network: ip, prefix: prefix).network == net { return why }
        if vmnetSubnets.contains(where: { IPv4Subnet(network: ip, prefix: $0.prefix).network == $0.network }) { return "a vmnet subnet" }
        if !allowPrivate, privateRanges.contains(where: { IPv4Subnet(network: ip, prefix: $0.1).network == $0.0 }) {
            return "a private or VPN address (the profile does not set allowPrivate)"
        }
        return nil
    }
}

/// Which allowed names DNS returned each address for: what an egress connection
/// to that address may name in its TLS ClientHello. Bounded, because a wildcard
/// over a zone that answers every name would otherwise let the guest grow the
/// gateway without end. Oldest addresses go first when a limit is reached; an
/// address at its limit of names keeps the ones it has.
public struct ResolvedNames: Sendable {
    public let maxAddresses: Int, maxNamesPerAddress: Int, maxNames: Int
    private var names: [UInt32: Set<String>] = [:]
    private var order: [UInt32] = []
    public private(set) var nameCount = 0

    public init(maxAddresses: Int = 4096, maxNamesPerAddress: Int = 16, maxNames: Int = 16384) {
        self.maxAddresses = maxAddresses; self.maxNamesPerAddress = maxNamesPerAddress; self.maxNames = maxNames
    }

    public var addressCount: Int { order.count }
    public func names(for a: UInt32) -> Set<String>? { names[a] }

    public mutating func remember(_ name: String, for a: UInt32) {
        if names[a] == nil { order.append(a); names[a] = [] }
        guard names[a]!.count < maxNamesPerAddress, names[a]!.insert(name).inserted else { return }
        nameCount += 1
        while order.count > maxAddresses || nameCount > maxNames {
            nameCount -= names.removeValue(forKey: order.removeFirst())?.count ?? 0
        }
    }
}

/// One DNS question, as the guest asked it.
public struct DNSQuery: Sendable {
    public static let typeA: UInt16 = 1
    public static let typeAAAA: UInt16 = 28

    public let id: UInt16
    public let flags: UInt16
    public let name: String
    public let qtype: UInt16
    let question: [UInt8]

    /// A standard query with one question and no compression; nil otherwise.
    public init?(_ b: [UInt8]) {
        guard let id = b.u16(0), let flags = b.u16(2), flags & 0x8000 == 0, flags & 0x7800 == 0, b.u16(4) == 1 else { return nil }
        var i = 12
        var labels: [String] = []
        while true {
            guard let len = b.u8(i).map(Int.init) else { return nil }
            i += 1
            if len == 0 { break }
            guard len <= 63, i + len <= b.count else { return nil }
            labels.append(String(decoding: b[i..<i + len], as: UTF8.self))
            i += len
        }
        guard let qtype = b.u16(i), b.u16(i + 2) == 1, let name = DNSName.normalize(labels.joined(separator: ".")) else { return nil }
        self.id = id; self.flags = flags; self.name = name; self.qtype = qtype
        question = Array(b[12..<i + 4])
    }

    public enum RCode: UInt16 { case ok = 0, serverFailure = 2, nameError = 3, refused = 5 }

    /// The answer: A records for `addresses`, or an error code.
    public func response(_ rcode: RCode, addresses: [UInt32] = [], ttl: UInt32 = 60) -> [UInt8] {
        let answers = rcode == .ok && qtype == Self.typeA ? addresses : []
        var b: [UInt8] = []
        b.put16(id); b.put16(0x8000 | flags & 0x0100 | 0x0080 | rcode.rawValue)
        b.put16(1); b.put16(UInt16(answers.count)); b.put16(0); b.put16(0)
        b += question
        for a in answers {
            b.put16(0xc00c); b.put16(Self.typeA); b.put16(1); b.put32(ttl); b.put16(4); b.put32(a)
        }
        return b
    }
}

/// The server name in a TLS ClientHello, read from the first bytes a guest sends on a connection.
public enum TLSClientHello {
    public enum Result: Equatable, Sendable {
        case needMore
        /// The connection does not start with a TLS handshake record.
        case notTLS
        case serverName(String)
        /// TLS, but no usable server name: refused.
        case noServerName
    }

    public static let maxRecord = 16384 + 5

    public static func inspect(_ b: [UInt8]) -> Result {
        guard let first = b.u8(0) else { return .needMore }
        guard first == 0x16 else { return .notTLS }
        guard let len = b.u16(3).map(Int.init) else { return .needMore }
        guard len <= 16384 else { return .noServerName }
        guard b.count >= 5 + len else { return .needMore }
        let r = Array(b[5..<5 + len])
        guard r.u8(0) == 1, let hlen = r.u32(0).map({ Int($0 & 0xffffff) }), 4 + hlen <= r.count else { return .noServerName }
        var i = 4 + 2 + 32
        guard let sid = r.u8(i).map(Int.init) else { return .noServerName }
        i += 1 + sid
        guard let cs = r.u16(i).map(Int.init) else { return .noServerName }
        i += 2 + cs
        guard let comp = r.u8(i).map(Int.init) else { return .noServerName }
        i += 1 + comp
        guard let extLen = r.u16(i).map(Int.init) else { return .noServerName }
        i += 2
        let end = i + extLen
        guard end <= 4 + hlen else { return .noServerName }
        while i + 4 <= end {
            guard let type = r.u16(i), let elen = r.u16(i + 2).map(Int.init), i + 4 + elen <= end else { return .noServerName }
            if type == 0 {
                // server_name_list: length, then entries of type (0 = host_name), length, name.
                var j = i + 6
                let listEnd = i + 4 + elen
                while j + 3 <= listEnd {
                    guard let nlen = r.u16(j + 1).map(Int.init), j + 3 + nlen <= listEnd else { return .noServerName }
                    if r[j] == 0 {
                        guard let n = DNSName.normalize(String(decoding: r[(j + 3)..<(j + 3 + nlen)], as: UTF8.self)) else { return .noServerName }
                        return .serverName(n)
                    }
                    j += 3 + nlen
                }
                return .noServerName
            }
            i += 4 + elen
        }
        return .noServerName
    }
}

/// One guest TCP connection, ended at the host. The guest's side is a real TCP
/// peer; the host's side is a socket the gateway reads and writes. Segments to
/// the guest come back from each call; the gateway puts addresses on them.
/// The link to the guest can drop frames, so unacknowledged data is resent.
public struct TCPFlow: Sendable {
    public enum State: Equatable, Sendable { case synReceived, established, closed }

    public let guestPort: UInt16
    public let remotePort: UInt16
    public private(set) var state = State.synReceived
    /// Set when the guest reset the connection, or the host gave up on it.
    public private(set) var reset = false
    /// The guest sent FIN: it will send no more data.
    public private(set) var guestClosed = false

    let iss: UInt32
    var rcvNxt: UInt32
    var sndUna: UInt32
    var sndNxt: UInt32
    var sndWnd: UInt32
    let mss: Int
    /// Bytes from the host not yet acknowledged by the guest; the first is at `dataStart`.
    var sendBuffer: [UInt8] = []
    var dataStart: UInt32
    var finQueued = false
    var accepted = false
    /// Bytes from the guest the host has not yet taken.
    public private(set) var toHost: [UInt8] = []
    var lastSend = 0.0
    var rto = 0.2
    var retries = 0

    public static let receiveCapacity = 256 * 1024
    public static let sendCapacity = 256 * 1024
    static let ourMSS: UInt16 = 1460
    static let maxRetries = 12

    public init(syn: TCPSegment, iss: UInt32) {
        guestPort = syn.srcPort; remotePort = syn.dstPort
        self.iss = iss
        rcvNxt = syn.seq &+ 1
        sndUna = iss; sndNxt = iss
        dataStart = iss &+ 1
        sndWnd = UInt32(syn.window)
        // Clamped from below too: an MSS of 0 would make every segment empty.
        mss = Int(max(536, min(syn.mss ?? 536, Self.ourMSS)))
    }

    var window: UInt16 { UInt16(clamping: max(0, Self.receiveCapacity - toHost.count)) }

    func segment(_ flags: TCPFlags, seq: UInt32, payload: [UInt8] = [], mss: UInt16? = nil) -> TCPSegment {
        TCPSegment(srcPort: remotePort, dstPort: guestPort, seq: seq, ack: rcvNxt, flags: flags, window: window, mss: mss, payload: payload)
    }

    /// Room for more bytes from the host.
    public var sendSpace: Int { state == .closed || finQueued ? 0 : max(0, Self.sendCapacity - sendBuffer.count) }

    /// Everything is done: both sides closed and acknowledged, or reset.
    public var isFinished: Bool {
        state == .closed || (guestClosed && finSent && sndUna == sndNxt && toHost.isEmpty)
    }

    /// The host's connection is up: answer the guest's SYN.
    public mutating func accept(now: Double) -> [TCPSegment] {
        guard state == .synReceived, !accepted else { return [] }
        accepted = true
        sndNxt = iss &+ 1
        lastSend = now
        return [segment([.syn, .ack], seq: iss, mss: Self.ourMSS)]
    }

    /// The host could not connect, or refused: reset the guest's connection.
    public mutating func abort() -> [TCPSegment] {
        guard state != .closed else { return [] }
        state = .closed; reset = true
        return [TCPSegment(srcPort: remotePort, dstPort: guestPort, seq: accepted ? sndNxt : 0, ack: rcvNxt, flags: [.rst, .ack], window: 0)]
    }

    public mutating func receive(_ seg: TCPSegment, now: Double) -> [TCPSegment] {
        guard state != .closed else { return [] }
        if seg.flags.contains(.rst) { state = .closed; reset = true; return [] }
        if seg.flags.contains(.syn) {
            // A resent SYN: our SYN-ACK was lost.
            if state == .synReceived && accepted && seg.seq &+ 1 == rcvNxt { return [segment([.syn, .ack], seq: iss, mss: Self.ourMSS)] }
            return []
        }
        var out: [TCPSegment] = []
        if seg.flags.contains(.ack) && accepted {
            let ack = seg.ack
            if Seq.gt(ack, sndUna) && Seq.le(ack, sndNxt) {
                if state == .synReceived { state = .established }
                let dataAcked = Int(Int32(bitPattern: ack &- dataStart))
                if dataAcked > 0 {
                    let n = min(dataAcked, sendBuffer.count)
                    sendBuffer.removeFirst(n)
                    dataStart = dataStart &+ UInt32(n)
                }
                sndUna = ack
                retries = 0; rto = 0.2; lastSend = now
            }
            if Seq.ge(ack, sndUna) {
                // An acceptable ACK: the guest is alive, whatever its window.
                retries = 0
                if sndWnd == 0 && seg.window > 0 { rto = 0.2 }
                sndWnd = UInt32(seg.window)
            }
        }
        guard state == .established else { return out }
        var consumed = false
        if !seg.payload.isEmpty || seg.flags.contains(.fin) {
            if seg.seq == rcvNxt && !guestClosed {
                let take = min(seg.payload.count, Int(window))
                if take > 0 { toHost += seg.payload[0..<take]; rcvNxt = rcvNxt &+ UInt32(take) }
                if seg.flags.contains(.fin) && take == seg.payload.count { rcvNxt = rcvNxt &+ 1; guestClosed = true }
            }
            // In order or not, tell the guest where we are.
            consumed = true
        }
        out += pump(now: now)
        if consumed && out.isEmpty { out.append(segment(.ack, seq: sndNxt)) }
        return out
    }

    /// Data from the host for the guest. Take at most `sendSpace` bytes before calling.
    public mutating func send(_ bytes: [UInt8], now: Double) -> [TCPSegment] {
        sendBuffer += bytes.prefix(sendSpace)
        return pump(now: now)
    }

    /// The host side closed: FIN once the buffered data is out.
    public mutating func closeFromHost(now: Double) -> [TCPSegment] {
        finQueued = true
        return pump(now: now)
    }

    /// Hands the host up to `max` bytes from the guest, and opens the window again.
    public mutating func takeFromGuest(_ max: Int) -> (bytes: [UInt8], segments: [TCPSegment]) {
        let before = window
        let n = min(max, toHost.count)
        let bytes = Array(toHost.prefix(n))
        toHost.removeFirst(n)
        // Tell the guest once the window has opened from below one segment.
        let update = state == .established && Int(before) < mss && Int(window) >= mss
        return (bytes, update ? [segment(.ack, seq: sndNxt)] : [])
    }

    var finSent: Bool { finQueued && sndNxt == dataStart &+ UInt32(sendBuffer.count) &+ 1 }

    mutating func pump(now: Double) -> [TCPSegment] {
        guard state == .established else { return [] }
        var out: [TCPSegment] = []
        while true {
            let offset = Int(Int32(bitPattern: sndNxt &- dataStart))
            let inFlight = Int(Int32(bitPattern: sndNxt &- sndUna))
            let room = Int(sndWnd) - inFlight
            if offset < sendBuffer.count {
                guard room > 0 else { break }
                let n = min(mss, room, sendBuffer.count - offset)
                guard n > 0 else { break }
                let payload = Array(sendBuffer[offset..<offset + n])
                let atEnd = offset + n == sendBuffer.count
                out.append(segment(atEnd ? [.ack, .psh] : .ack, seq: sndNxt, payload: payload))
                if out.count == 1 && sndUna == sndNxt { lastSend = now }
                sndNxt = sndNxt &+ UInt32(n)
            } else if finQueued && !finSent {
                if sndUna == sndNxt { lastSend = now }
                out.append(segment([.fin, .ack], seq: sndNxt))
                sndNxt = sndNxt &+ 1
            } else { break }
        }
        return out
    }

    /// Resends what the guest has not acknowledged, and gives up after `maxRetries`
    /// timeouts with no acceptable ACK in between.
    public mutating func tick(now: Double) -> [TCPSegment] {
        guard state != .closed, accepted else { return [] }
        if state == .established && sndWnd == 0 && !sendBuffer.isEmpty {
            // The guest's window is shut. A slow reader is not a dead one: probe it with
            // the first unacknowledged byte, and never give up for this alone.
            guard now - lastSend >= rto else { return [] }
            rto = min(rto * 2, 3)
            lastSend = now
            return [segment(.ack, seq: dataStart, payload: [sendBuffer[0]])]
        }
        guard sndUna != sndNxt, now - lastSend >= rto else { return [] }
        retries += 1
        if retries > Self.maxRetries { return abort() }
        rto = min(rto * 2, 3)
        lastSend = now
        if state == .synReceived { return [segment([.syn, .ack], seq: iss, mss: Self.ourMSS)] }
        // Go back to the first unacknowledged byte.
        sndNxt = sndUna
        return pump(now: now)
    }
}

extension Seq {
    public static func ge(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) >= 0 }
}
