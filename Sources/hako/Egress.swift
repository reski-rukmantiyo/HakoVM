import Darwin
import Dispatch
import Foundation
import HakoCore

// `--net egress:PROFILE`: the guest's NIC is connected to a gateway in this
// process. The gateway answers ARP for itself, serves DNS for the names the
// profile allows, and ends each guest TCP connection here, opening a host
// socket only to an address DNS returned for an allowed name (and, for TLS,
// only when the ClientHello names that host). Nothing else leaves: no UDP but
// DNS, no ICMP, no IPv6. Every refusal is logged to ~/.hako/egress.log.
//
// The guest is alone on its network: egress VMs cannot reach each other.

final class EgressGateway: NetAttachment, @unchecked Sendable {
    // 192.0.2.0/24, TEST-NET-1: never routed. Not 198.18.0.0/15, which proxy tools
    // with a "fake IP" DNS mode hand out from the Mac's own resolver.
    static let subnet = IPv4Subnet(network: 192 << 24 | 2 << 8, prefix: 24)
    static let gatewayIP = subnet.gateway
    static let guestIP = subnet.gateway + 1
    static let gatewayMAC = MACAddress48.local(gatewayIP)
    static let guestMAC = MACAddress48.local(guestIP)
    static let maxFlows = 256
    static let maxLookups = 32

    static var profilesDir: URL { Env.root.appending(path: "egress") }
    static var logPath: URL { Env.root.appending(path: "egress.log") }

    static func loadProfile(_ name: String) throws -> EgressProfile {
        try NetName.validate(name)
        let url = profilesDir.appending(path: "\(name).json")
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw HakoError("no egress profile \(name): create \(url.path) with {\"hosts\": [\"example.com\", \"*.example.org\"]}")
        }
        do { return try EgressProfile.parse(data) } catch { throw HakoError("\(url.path): \(error)") }
    }

    let nic: FileHandleNIC
    private let vmFD: Int32
    private let fd: Int32
    private let wakeR: Int32, wakeW: Int32
    private let profile: EgressProfile
    private let profileName: String
    private let sandbox: String
    private let log: RefusalLog
    private let lock = NSLock()
    private var stopping = false
    /// Set once the wake pipe is closed; a lookup that finishes later must not write to the number.
    private var wakeClosed = false
    private var lookups: [(DNSQuery, UInt16, [UInt32]?)] = []
    private var inFlightLookups = 0
    private var thread: Thread?

    // Loop-thread state.
    private struct Key: Hashable { let guestPort: UInt16; let ip: UInt32; let port: UInt16 }
    private enum ServerName { case pending, allowed }
    private final class Flow {
        var tcp: TCPFlow
        let sock: Int32
        let names: Set<String>
        var connecting = true
        var sni = ServerName.pending
        var up: [UInt8] = []
        var hostEOF = false
        var shutWrite = false
        init(tcp: TCPFlow, sock: Int32, names: Set<String>) { self.tcp = tcp; self.sock = sock; self.names = names }
    }
    private var flows: [Key: Flow] = [:]
    /// Address -> the allowed names DNS returned it for. DNS TTLs are not followed.
    private var resolved = ResolvedNames()
    private var ipID: UInt16 = 0
    private var hostAddresses: Set<UInt32> = []
    private var vmnetSubnets: [IPv4Subnet] = []

    init(profile name: String, sandbox: String) throws {
        profile = try Self.loadProfile(name)
        profileName = name
        self.sandbox = sandbox
        log = RefusalLog(path: Self.logPath.path)
        let pair = try FramePair.make()
        vmFD = pair.vm; fd = pair.plane
        var p: [Int32] = [0, 0]
        guard pipe(&p) == 0 else { Darwin.close(pair.vm); Darwin.close(pair.plane); throw HakoError("pipe: \(String(cString: strerror(errno)))") }
        wakeR = p[0]; wakeW = p[1]
        for f in p { _ = fcntl(f, F_SETFD, FD_CLOEXEC); _ = fcntl(f, F_SETFL, O_NONBLOCK) }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        nic = try FileHandleNIC(fd: vmFD, address: Self.guestIP, prefix: Self.subnet.prefix, gateway: Self.gatewayIP, mac: Self.guestMAC)
        refreshHostAddresses()
        let t = Thread { [self] in loop() }
        t.name = "egress gateway"
        thread = t
        t.start()
    }

    var dns: String { IPv4Subnet.format(Self.gatewayIP) }

    func close() {
        let first = lock.withLock { () -> Bool in
            defer { stopping = true }
            return !stopping
        }
        if first { wake() }
    }

    func park() { Self.parked.withLock { $0.append(self) } }
    private static let parked = NSLockBox<[EgressGateway]>([])

    private func wake() {
        lock.withLock {
            guard !wakeClosed else { return }
            var b: UInt8 = 1
            _ = write(wakeW, &b, 1)
        }
    }

    private func refreshHostAddresses() {
        var head: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&head) == 0 else { return }
        defer { freeifaddrs(head) }
        var addrs: Set<UInt32> = [], subnets: [IPv4Subnet] = []
        var p = head
        while let ifa = p?.pointee {
            defer { p = ifa.ifa_next }
            guard let a = ifa.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) else { continue }
            let addr = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            addrs.insert(addr)
            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("bridge") || name.hasPrefix("vmenet"), let m = ifa.ifa_netmask {
                let mask = m.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
                subnets.append(IPv4Subnet(network: addr, prefix: mask.nonzeroBitCount))
            }
        }
        hostAddresses = addrs; vmnetSubnets = subnets
    }

    private func refusal(_ ip: UInt32) -> String? {
        // An answer inside the guest's own subnet would be on-link for it, and unreachable.
        if IPv4Subnet(network: ip, prefix: Self.subnet.prefix).network == Self.subnet.network { return "the egress network's own subnet" }
        return EgressAddressPolicy.refusal(ip, hostAddresses: hostAddresses, vmnetSubnets: vmnetSubnets, allowPrivate: profile.allowPrivate)
    }

    // MARK: the loop

    private func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 65536)
        var lastTick = now()
        while !lock.withLock({ stopping }) {
            let keys = Array(flows.keys)
            var pfds = [pollfd(fd: wakeR, events: Int16(POLLIN), revents: 0), pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
            for k in keys {
                let f = flows[k]!
                var ev: Int32 = 0
                if f.connecting || !f.up.isEmpty { ev |= POLLOUT }
                if !f.connecting && !f.hostEOF && f.tcp.sendSpace > 0 { ev |= POLLIN }
                pfds.append(pollfd(fd: f.sock, events: Int16(ev), revents: 0))
            }
            let n = poll(&pfds, nfds_t(pfds.count), 50)
            if n < 0 && errno != EINTR { break }
            if pfds[0].revents != 0 {
                var b = [UInt8](repeating: 0, count: 64)
                while read(wakeR, &b, b.count) > 0 {}
                let done = lock.withLock { () -> [(DNSQuery, UInt16, [UInt32]?)] in defer { lookups = [] }; return lookups }
                for (q, port, addrs) in done { answer(q, port: port, addresses: addrs) }
            }
            if pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                for _ in 0..<256 {
                    // This process holds the VM's end too, so the socket never reaches end of file.
                    let m = recv(fd, &buf, buf.count, 0)
                    if m < 0 { break }
                    if m > 0 { guestFrame(Array(buf[0..<m])) }
                }
            }
            for (i, k) in keys.enumerated() where pfds[i + 2].revents != 0 {
                if let f = flows[k] { socketEvent(k, f, pfds[i + 2].revents) }
            }
            for (k, f) in flows { pumpUp(k, f) }
            let t = now()
            if t - lastTick >= 0.05 {
                lastTick = t
                for (k, f) in flows { emit(f.tcp.tick(now: t), k) }
            }
            // A finished flow may still hold the guest's last bytes for the host.
            for (k, f) in flows where f.tcp.state == .closed || (f.tcp.isFinished && f.up.isEmpty && f.shutWrite) {
                Darwin.close(f.sock)
                flows[k] = nil
            }
        }
        for f in flows.values { Darwin.close(f.sock) }
        flows = [:]
        Darwin.close(fd); Darwin.close(vmFD)
        lock.withLock { wakeClosed = true; Darwin.close(wakeR); Darwin.close(wakeW) }
    }

    // MARK: frames from the guest

    private func guestFrame(_ frame: [UInt8]) {
        guard let eth = EthernetFrame(frame), eth.src == Self.guestMAC else { return }
        switch eth.type {
        case EtherType.arp:
            guard let arp = ARPPacket(eth.payload), arp.op == ARPPacket.request, arp.senderMAC == Self.guestMAC,
                  arp.senderIP == Self.guestIP, arp.targetIP == Self.gatewayIP else { return }
            let reply = ARPPacket(op: ARPPacket.reply, senderMAC: Self.gatewayMAC, senderIP: Self.gatewayIP, targetMAC: Self.guestMAC, targetIP: Self.guestIP)
            sendFrame(EthernetFrame.build(dst: Self.guestMAC, src: Self.gatewayMAC, type: EtherType.arp, payload: reply.bytes))
        case EtherType.ipv4:
            guard eth.dst == Self.gatewayMAC, let ip = IPv4Packet(eth.payload), ip.src == Self.guestIP, !ip.isFragment else { return }
            switch ip.proto {
            case IPProto.udp:
                guard let udp = UDPDatagram(ip.payload) else { return }
                if ip.dst == Self.gatewayIP && udp.dstPort == 53 {
                    dnsQuery(udp)
                } else {
                    log.refused(sandbox: sandbox, profile: profileName, what: "udp", target: IPv4Subnet.format(ip.dst), port: udp.dstPort, reason: "only DNS to the gateway")
                }
            case IPProto.tcp:
                guard let seg = TCPSegment(ip.payload) else { return }
                tcpSegment(seg, to: ip.dst)
            default:
                return
            }
        default:
            return
        }
    }

    private func sendFrame(_ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
    }

    private func sendIP(from src: UInt32, proto: UInt8, payload: [UInt8]) {
        ipID &+= 1
        let packet = IPv4Packet.build(src: src, dst: Self.guestIP, proto: proto, payload: payload, id: ipID)
        sendFrame(EthernetFrame.build(dst: Self.guestMAC, src: Self.gatewayMAC, type: EtherType.ipv4, payload: packet))
    }

    // MARK: DNS

    private func dnsQuery(_ udp: UDPDatagram) {
        guard let q = DNSQuery(udp.payload) else { return }
        guard profile.allows(q.name) else {
            log.refused(sandbox: sandbox, profile: profileName, what: "dns", target: q.name, port: 53, reason: "name not in the profile")
            reply(q, port: udp.srcPort, q.response(.nameError))
            return
        }
        guard q.qtype == DNSQuery.typeA else { reply(q, port: udp.srcPort, q.response(.ok)); return }
        let admitted = lock.withLock { () -> Bool in
            guard inFlightLookups < Self.maxLookups else { return false }
            inFlightLookups += 1
            return true
        }
        guard admitted else { reply(q, port: udp.srcPort, q.response(.serverFailure)); return }
        let port = udp.srcPort
        DispatchQueue.global().async { [self] in
            let addrs = Self.resolve(q.name)
            lock.withLock { lookups.append((q, port, addrs)); inFlightLookups -= 1 }
            wake()
        }
    }

    private func answer(_ q: DNSQuery, port: UInt16, addresses: [UInt32]?) {
        guard let addresses else { reply(q, port: port, q.response(.serverFailure)); return }
        refreshHostAddresses()
        var usable: [UInt32] = []
        for a in addresses {
            if let why = refusal(a) {
                log.refused(sandbox: sandbox, profile: profileName, what: "dns", target: "\(q.name) -> \(IPv4Subnet.format(a))", port: 53, reason: why)
            } else {
                usable.append(a)
                resolved.remember(q.name, for: a)
            }
        }
        reply(q, port: port, usable.isEmpty ? q.response(.nameError) : q.response(.ok, addresses: usable))
    }

    private func reply(_ q: DNSQuery, port: UInt16, _ bytes: [UInt8]) {
        sendIP(from: Self.gatewayIP, proto: IPProto.udp,
               payload: UDPDatagram.build(src: Self.gatewayIP, dst: Self.guestIP, srcPort: 53, dstPort: port, payload: bytes))
    }

    /// IPv4 addresses of `name`, from the Mac's resolver; nil when the lookup failed.
    static func resolve(_ name: String) -> [UInt32]? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>? = nil
        let rc = getaddrinfo(name, nil, &hints, &res)
        if rc == EAI_NONAME { return [] }
        guard rc == 0 else { return nil }
        defer { freeaddrinfo(res) }
        var out: [UInt32] = []
        var p = res
        while let ai = p?.pointee {
            defer { p = ai.ai_next }
            guard let sa = ai.ai_addr, ai.ai_family == AF_INET else { continue }
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if !out.contains(a) { out.append(a) }
        }
        return out
    }

    // MARK: TCP

    private func emit(_ segments: [TCPSegment], _ k: Key) {
        for s in segments { sendIP(from: k.ip, proto: IPProto.tcp, payload: s.build(src: k.ip, dst: Self.guestIP)) }
    }

    private func tcpSegment(_ seg: TCPSegment, to dst: UInt32) {
        let k = Key(guestPort: seg.srcPort, ip: dst, port: seg.dstPort)
        if let f = flows[k] {
            emit(f.tcp.receive(seg, now: now()), k)
            return
        }
        guard seg.flags.contains(.syn), !seg.flags.contains(.ack) else {
            if !seg.flags.contains(.rst) {
                // Not a connection we know: reset it.
                let rst = seg.flags.contains(.ack)
                    ? TCPSegment(srcPort: seg.dstPort, dstPort: seg.srcPort, seq: seg.ack, ack: 0, flags: .rst, window: 0)
                    : TCPSegment(srcPort: seg.dstPort, dstPort: seg.srcPort, seq: 0, ack: seg.seq &+ seg.length, flags: [.rst, .ack], window: 0)
                emit([rst], k)
            }
            return
        }
        var tcp = TCPFlow(syn: seg, iss: UInt32.random(in: 0...UInt32.max))
        let target = IPv4Subnet.format(dst)
        func refuse(_ why: String) {
            log.refused(sandbox: sandbox, profile: profileName, what: "tcp", target: target, port: seg.dstPort, reason: why)
            emit(tcp.abort(), k)
        }
        guard let names = resolved.names(for: dst) else { refuse("address not returned by DNS for an allowed name"); return }
        guard flows.count < Self.maxFlows else { refuse("too many connections"); return }
        // The Mac may have gained this address since DNS answered. Refreshed only for
        // a SYN that would otherwise connect, so a SYN flood costs no interface walks.
        refreshHostAddresses()
        if let why = refusal(dst) { refuse(why); return }
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { emit(tcp.abort(), k); return }
        _ = fcntl(sock, F_SETFD, FD_CLOEXEC)
        _ = fcntl(sock, F_SETFL, O_NONBLOCK)
        var one: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = seg.dstPort.bigEndian
        addr.sin_addr.s_addr = dst.bigEndian
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard rc == 0 || errno == EINPROGRESS else { Darwin.close(sock); emit(tcp.abort(), k); return }
        flows[k] = Flow(tcp: tcp, sock: sock, names: names)
    }

    private func socketEvent(_ k: Key, _ f: Flow, _ revents: Int16) {
        if f.connecting {
            guard revents & Int16(POLLOUT | POLLERR | POLLHUP) != 0 else { return }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(f.sock, SOL_SOCKET, SO_ERROR, &err, &len)
            if err != 0 { emit(f.tcp.abort(), k); return }
            f.connecting = false
            emit(f.tcp.accept(now: now()), k)
            return
        }
        if revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 && !f.hostEOF {
            let space = f.tcp.sendSpace
            guard space > 0 else { return }
            var buf = [UInt8](repeating: 0, count: min(space, 65536))
            let n = read(f.sock, &buf, buf.count)
            if n > 0 {
                emit(f.tcp.send(Array(buf[0..<n]), now: now()), k)
            } else if n == 0 {
                f.hostEOF = true
                emit(f.tcp.closeFromHost(now: now()), k)
            } else if errno != EAGAIN && errno != EINTR {
                emit(f.tcp.abort(), k)
            }
        }
    }

    /// Moves the guest's bytes to the host socket, once the server name is checked.
    private func pumpUp(_ k: Key, _ f: Flow) {
        guard !f.connecting, f.tcp.state != .closed else { return }
        if f.sni == .pending {
            switch TLSClientHello.inspect(f.tcp.toHost) {
            case .needMore:
                if f.tcp.toHost.count < TLSClientHello.maxRecord && !f.tcp.guestClosed { return }
                refuseFlow(k, f, "incomplete TLS ClientHello")
                return
            case .notTLS:
                guard !profile.tlsOnly else { refuseFlow(k, f, "not TLS, and the profile is tlsOnly"); return }
                f.sni = .allowed
            case .serverName(let n):
                guard f.names.contains(n) else { refuseFlow(k, f, "TLS server name \(n) is not a name DNS returned this address for"); return }
                f.sni = .allowed
            case .noServerName:
                refuseFlow(k, f, "TLS without a server name"); return
            }
        }
        if f.up.isEmpty && !f.tcp.toHost.isEmpty {
            let (bytes, segs) = f.tcp.takeFromGuest(65536)
            f.up = bytes
            emit(segs, k)
        }
        while !f.up.isEmpty {
            let n = f.up.withUnsafeBytes { write(f.sock, $0.baseAddress, $0.count) }
            if n > 0 { f.up.removeFirst(n); continue }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
            emit(f.tcp.abort(), k)
            return
        }
        if f.tcp.guestClosed && f.tcp.toHost.isEmpty && !f.shutWrite {
            f.shutWrite = true
            shutdown(f.sock, SHUT_WR)
        }
    }

    private func refuseFlow(_ k: Key, _ f: Flow, _ why: String) {
        log.refused(sandbox: sandbox, profile: profileName, what: "tcp", target: IPv4Subnet.format(k.ip), port: k.port, reason: why)
        emit(f.tcp.abort(), k)
    }
}

/// Appends one JSON line per refusal. A guest that floods refusals stops being
/// logged after `limit` lines, so it cannot fill the disk.
final class RefusalLog: @unchecked Sendable {
    let path: String
    private let lock = NSLock()
    private var count = 0
    static let limit = 1000
    static let maxBytes: off_t = 10 << 20

    init(path: String) { self.path = path }

    func refused(sandbox: String, profile: String, what: String, target: String, port: UInt16, reason: String) {
        let line: [String: Any]? = lock.withLock {
            count += 1
            if count > Self.limit + 1 { return nil }
            if count == Self.limit + 1 {
                return ["time": ISO8601DateFormatter().string(from: Date()), "sandbox": sandbox, "profile": profile,
                        "refused": "more", "reason": "further refusals from this sandbox are not logged"]
            }
            return ["time": ISO8601DateFormatter().string(from: Date()), "sandbox": sandbox, "profile": profile,
                    "refused": what, "target": target, "port": Int(port), "reason": reason]
        }
        guard let line, var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        // Many short-lived sandboxes add up: past `maxBytes` the log moves to egress.log.1.
        // Under a lock shared by every hako process, so two of them never rotate twice.
        let lockFD = open(path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { return }
        defer { Darwin.close(lockFD) }
        flock(lockFD, LOCK_EX)
        var st = stat()
        if stat(path, &st) == 0, st.st_size > Self.maxBytes { rename(path, path + ".1") }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        Darwin.close(fd)
    }
}
