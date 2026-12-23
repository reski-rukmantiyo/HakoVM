import Foundation
import Testing
@testable import HakoCore

private let macA = MACAddress48.local(0xa), macB = MACAddress48.local(0xb), macC = MACAddress48.local(0xc)
private func ip(_ s: String) -> UInt32 { IPv4Subnet.address(s)! }

private func arpFrame(from mac: MACAddress48, _ sip: String, asking tip: String, op: UInt16 = ARPPacket.request, ethSrc: MACAddress48? = nil) -> [UInt8] {
    let a = ARPPacket(op: op, senderMAC: mac, senderIP: ip(sip), targetMAC: MACAddress48([0, 0, 0, 0, 0, 0])!, targetIP: ip(tip))
    return EthernetFrame.build(dst: .broadcast, src: ethSrc ?? mac, type: EtherType.arp, payload: a.bytes)
}

private func udpFrame(from mac: MACAddress48, to dmac: MACAddress48, _ sip: String, _ dip: String, payload: [UInt8] = [1, 2, 3]) -> [UInt8] {
    let u = UDPDatagram.build(src: ip(sip), dst: ip(dip), srcPort: 4000, dstPort: 5000, payload: payload)
    return EthernetFrame.build(dst: dmac, src: mac, type: EtherType.ipv4, payload: IPv4Packet.build(src: ip(sip), dst: ip(dip), proto: IPProto.udp, payload: u))
}

@Suite struct PacketTests {
    @Test func builtHeadersCarryValidChecksums() throws {
        let packet = IPv4Packet.build(src: ip("10.0.0.2"), dst: ip("10.0.0.3"), proto: IPProto.tcp, payload: [9, 9])
        #expect(Checksum.finish(Checksum.add(Array(packet[0..<20]))) == 0)
        let seg = TCPSegment(srcPort: 1, dstPort: 2, seq: 7, ack: 8, flags: [.syn, .ack], window: 100, mss: 1460, payload: [1, 2, 3])
        let t = seg.build(src: ip("10.0.0.2"), dst: ip("10.0.0.3"))
        #expect(Checksum.finish(Checksum.add(t, to: Checksum.pseudo(src: ip("10.0.0.2"), dst: ip("10.0.0.3"), proto: IPProto.tcp, length: t.count))) == 0)
        #expect(TCPSegment(t) == seg)
        let u = UDPDatagram.build(src: 1, dst: 2, srcPort: 53, dstPort: 9, payload: [1, 2, 3])
        #expect(Checksum.finish(Checksum.add(u, to: Checksum.pseudo(src: 1, dst: 2, proto: IPProto.udp, length: u.count))) == 0)
        #expect(UDPDatagram(u)?.payload == [1, 2, 3])
    }

    @Test func parsesWhatItBuilds() throws {
        let f = udpFrame(from: macA, to: macB, "10.0.0.2", "10.0.0.3")
        let eth = try #require(EthernetFrame(f))
        #expect(eth.src == macA && eth.dst == macB && eth.type == EtherType.ipv4)
        let p = try #require(IPv4Packet(eth.payload))
        #expect(p.src == ip("10.0.0.2") && p.dst == ip("10.0.0.3") && p.proto == IPProto.udp && !p.isFragment)
    }

    @Test func truncatedOrGarbageInputNeverCrashes() {
        let frames = [udpFrame(from: macA, to: macB, "10.0.0.2", "10.0.0.3"), arpFrame(from: macA, "10.0.0.2", asking: "10.0.0.3")]
        for f in frames {
            for n in 0...f.count {
                let b = Array(f.prefix(n))
                _ = EthernetFrame(b).map { (ARPPacket($0.payload), IPv4Packet($0.payload).map { UDPDatagram($0.payload) }) }
                _ = TCPSegment(b); _ = DNSQuery(b); _ = TLSClientHello.inspect(b)
            }
        }
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            let b = (0..<Int.random(in: 0...80, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            _ = EthernetFrame(b); _ = ARPPacket(b); _ = IPv4Packet(b); _ = UDPDatagram(b); _ = TCPSegment(b)
            _ = DNSQuery(b); _ = TLSClientHello.inspect([0x16] + b)
        }
    }

    @Test func ipv4LengthBeyondTheBufferIsRejected() {
        var p = IPv4Packet.build(src: 1, dst: 2, proto: IPProto.udp, payload: [1, 2, 3, 4])
        p[2] = 0x40
        #expect(IPv4Packet(p) == nil)
    }
}

@Suite struct SwitchTableTests {
    func table() -> SwitchTable {
        var t = SwitchTable()
        t.add(1, .init(mac: macA, ip: ip("10.9.0.2")))
        t.add(2, .init(mac: macB, ip: ip("10.9.0.3")))
        t.add(3, .init(mac: macC, ip: ip("10.9.0.4")))
        return t
    }

    @Test func forwardsBetweenPortsWithTheirOwnAddresses() {
        #expect(table().decide(udpFrame(from: macA, to: macB, "10.9.0.2", "10.9.0.3"), from: 1) == .forward(2))
        #expect(table().decide(udpFrame(from: macC, to: macA, "10.9.0.4", "10.9.0.2"), from: 3) == .forward(1))
    }

    @Test func answersARPForAnotherPort() throws {
        guard case .reply(let bytes) = table().decide(arpFrame(from: macA, "10.9.0.2", asking: "10.9.0.3"), from: 1) else {
            Issue.record("no ARP reply"); return
        }
        let eth = try #require(EthernetFrame(bytes))
        let arp = try #require(ARPPacket(eth.payload))
        #expect(eth.dst == macA && eth.src == macB)
        #expect(arp.op == ARPPacket.reply && arp.senderMAC == macB && arp.senderIP == ip("10.9.0.3") && arp.targetIP == ip("10.9.0.2"))
    }

    @Test func dropsSpoofedAndUnknownTraffic() {
        let t = table()
        let drops: [([UInt8], Int, String)] = [
            (udpFrame(from: macA, to: macB, "10.9.0.9", "10.9.0.3"), 1, "spoofed source IP"),
            (udpFrame(from: macC, to: macB, "10.9.0.2", "10.9.0.3"), 1, "spoofed source MAC"),
            (udpFrame(from: macA, to: macB, "10.9.0.4", "10.9.0.3"), 1, "another port's IP"),
            (udpFrame(from: macA, to: macB, "10.9.0.2", "10.9.0.4"), 1, "MAC of one port, IP of another"),
            (udpFrame(from: macA, to: .broadcast, "10.9.0.2", "10.9.0.255"), 1, "broadcast"),
            (udpFrame(from: macA, to: macA, "10.9.0.2", "10.9.0.2"), 1, "to itself"),
            (udpFrame(from: macA, to: macB, "10.9.0.2", "1.1.1.1"), 1, "outside the network"),
            (udpFrame(from: macA, to: macB, "10.9.0.2", "10.9.0.3"), 9, "unknown port"),
            (arpFrame(from: macA, "10.9.0.2", asking: "10.9.0.1"), 1, "ARP for the gateway"),
            (arpFrame(from: macA, "10.9.0.2", asking: "10.9.0.2"), 1, "gratuitous ARP"),
            (arpFrame(from: macA, "10.9.0.3", asking: "10.9.0.4"), 1, "ARP claiming another IP"),
            (arpFrame(from: macB, "10.9.0.3", asking: "10.9.0.4", ethSrc: macA), 1, "ARP claiming another MAC"),
            (arpFrame(from: macA, "10.9.0.2", asking: "10.9.0.3", op: ARPPacket.reply), 1, "ARP reply"),
            (EthernetFrame.build(dst: macB, src: macA, type: 0x86dd, payload: [0x60] + [UInt8](repeating: 0, count: 39)), 1, "IPv6"),
            ([1, 2, 3], 1, "short"),
        ]
        for (frame, port, what) in drops {
            if case .drop = t.decide(frame, from: port) {} else { Issue.record("not dropped: \(what)") }
        }
    }

    @Test func aRemovedPortGetsNothing() {
        var t = table()
        t.remove(2)
        if case .drop = t.decide(udpFrame(from: macA, to: macB, "10.9.0.2", "10.9.0.3"), from: 1) {} else { Issue.record("forwarded to a removed port") }
        if case .drop = t.decide(arpFrame(from: macA, "10.9.0.2", asking: "10.9.0.3"), from: 1) {} else { Issue.record("ARP for a removed port") }
    }
}

@Suite struct EgressRuleTests {
    @Test func profileMatchesExactNamesAndWildcardsBelow() throws {
        let p = try EgressProfile(hosts: ["PyPI.org.", "*.pythonhosted.org"])
        #expect(p.allows("pypi.org") && p.allows("PYPI.ORG.") && p.allows("files.pythonhosted.org") && p.allows("a.b.pythonhosted.org"))
        #expect(!p.allows("pythonhosted.org") && !p.allows("evilpythonhosted.org") && !p.allows("www.pypi.org") && !p.allows("pypi.org.evil.com"))
        #expect(!p.allows("") && !p.allows("pypi..org") && !p.allows("pypi.org/x"))
    }

    @Test func profileRejectsBadPatterns() throws {
        for bad in ["*", "*.com", "", "a..b", "*.*.x.org", "exa mple.com", "ex/ample.com", "**.x.org", "x.*.org"] {
            #expect(throws: HakoError.self, "\(bad)") { try EgressProfile(hosts: [bad]) }
        }
        #expect(throws: HakoError.self) { try EgressProfile.parse(Data("[]".utf8)) }
        #expect(throws: HakoError.self) { try EgressProfile.parse(Data(#"{"hosts": "x.org"}"#.utf8)) }
        #expect(try EgressProfile.parse(Data(#"{"hosts": ["x.org"]}"#.utf8)).allows("x.org"))
        #expect(try EgressProfile.parse(Data(#"{"hosts": ["x.org"]}"#.utf8)).tlsOnly == false)
        #expect(try EgressProfile.parse(Data(#"{"hosts": ["x.org"], "tlsOnly": true}"#.utf8)).tlsOnly)
        #expect(try EgressProfile.parse(Data(#"{"hosts": ["x.org"]}"#.utf8)).allowPrivate == false)
        #expect(try EgressProfile.parse(Data(#"{"hosts": ["x.org"], "allowPrivate": true}"#.utf8)).allowPrivate)
    }

    @Test func addressPolicy() {
        let host: Set<UInt32> = [ip("192.168.68.54")], vmnet = [try! IPv4Subnet.parse("192.168.100.0/24")]
        for (a, refused) in [("127.0.0.1", true), ("127.9.9.9", true), ("0.0.0.0", true), ("169.254.169.254", true), ("224.0.0.1", true),
                             ("255.255.255.255", true), ("192.168.68.54", true), ("192.168.100.7", true),
                             ("192.168.68.1", true), ("10.1.2.3", true), ("172.20.0.1", true), ("100.100.1.1", true),
                             ("104.20.23.154", false), ("172.32.0.1", false), ("100.128.0.1", false), ("198.18.0.5", false)] {
            #expect((EgressAddressPolicy.refusal(ip(a), hostAddresses: host, vmnetSubnets: vmnet) != nil) == refused, "\(a)")
        }
        // allowPrivate opens the private ranges, not the Mac or vmnet.
        for (a, refused) in [("192.168.68.1", false), ("10.1.2.3", false), ("100.100.1.1", false), ("192.168.68.54", true), ("192.168.100.7", true), ("127.0.0.1", true)] {
            #expect((EgressAddressPolicy.refusal(ip(a), hostAddresses: host, vmnetSubnets: vmnet, allowPrivate: true) != nil) == refused, "\(a)")
        }
        #expect(EgressAddressPolicy.refusal(ip("192.168.68.54"), hostAddresses: host, vmnetSubnets: vmnet) == "an address of this Mac")
    }

    @Test func resolvedNamesStayBounded() {
        var r = ResolvedNames(maxAddresses: 3, maxNamesPerAddress: 2, maxNames: 5)
        r.remember("a.x", for: 1); r.remember("b.x", for: 1); r.remember("c.x", for: 1); r.remember("a.x", for: 1)
        #expect(r.names(for: 1) == ["a.x", "b.x"] && r.nameCount == 2)
        r.remember("d.x", for: 2); r.remember("e.x", for: 2); r.remember("f.x", for: 3)
        #expect(r.nameCount == 5 && r.addressCount == 3)
        // A sixth name pushes out the oldest address and its two names.
        r.remember("g.x", for: 3)
        #expect(r.names(for: 1) == nil && r.nameCount == 4 && r.names(for: 3) == ["f.x", "g.x"])
        r.remember("h.x", for: 4)
        #expect(r.addressCount == 3 && r.names(for: 2) != nil)
        // A guest asking for endless names keeps the cache at its limits.
        var big = ResolvedNames()
        for i in 0..<100_000 { big.remember("r\(i).zone.example", for: UInt32(i % 7)) }
        #expect(big.nameCount <= 16384 && big.addressCount == 7)
    }

    static func query(_ name: String, type: UInt16 = DNSQuery.typeA, flags: UInt16 = 0x0100) -> [UInt8] {
        var b: [UInt8] = []
        b.put16(0x1234); b.put16(flags); b.put16(1); b.put16(0); b.put16(0); b.put16(0)
        for l in name.split(separator: ".") { b.append(UInt8(l.utf8.count)); b += Array(l.utf8) }
        b.append(0); b.put16(type); b.put16(1)
        return b
    }

    @Test func dnsQueryAndAnswer() throws {
        let q = try #require(DNSQuery(Self.query("Example.COM")))
        #expect(q.name == "example.com" && q.qtype == DNSQuery.typeA && q.id == 0x1234)
        let r = q.response(.ok, addresses: [ip("1.2.3.4"), ip("5.6.7.8")])
        #expect(r.u16(0) == 0x1234 && r.u16(2) == 0x8180 && r.u16(6) == 2)
        #expect(r.u32(r.count - 4) == ip("5.6.7.8"))
        let nx = q.response(.nameError)
        #expect(nx.u16(2)! & 0x000f == 3 && nx.u16(6) == 0)
        // AAAA never gets A records.
        let six = try #require(DNSQuery(Self.query("example.com", type: DNSQuery.typeAAAA)))
        #expect(six.response(.ok, addresses: [1]).u16(6) == 0)
    }

    @Test func dnsRejectsResponsesCompressionAndOddNames() {
        #expect(DNSQuery(Self.query("example.com", flags: 0x8100)) == nil)
        #expect(DNSQuery(Self.query("example.com", flags: 0x2900)) == nil)  // opcode 5
        var compressed = Self.query("example.com")
        compressed.replaceSubrange(12..<13, with: [0xc0])
        #expect(DNSQuery(compressed) == nil)
        #expect(DNSQuery(Self.query("bad name.com")) == nil)
    }

    static func clientHello(sni: String?) -> [UInt8] {
        var ext: [UInt8] = []
        if let sni {
            let n = Array(sni.utf8)
            var e: [UInt8] = []
            e.put16(UInt16(n.count + 3)); e.append(0); e.put16(UInt16(n.count)); e += n
            ext.put16(0); ext.put16(UInt16(e.count)); ext += e
        }
        ext.put16(0x002b); ext.put16(3); ext += [2, 3, 4]  // supported_versions
        var body: [UInt8] = [3, 3] + [UInt8](repeating: 7, count: 32) + [0]
        body.put16(2); body += [0x13, 0x01]; body += [1, 0]
        body.put16(UInt16(ext.count)); body += ext
        var hs: [UInt8] = [1, 0]
        hs.put16(UInt16(body.count)); hs += body
        var rec: [UInt8] = [0x16, 3, 1]
        rec.put16(UInt16(hs.count)); rec += hs
        return rec
    }

    @Test func readsTheServerName() {
        let hello = Self.clientHello(sni: "Files.PythonHosted.org")
        #expect(TLSClientHello.inspect(hello) == .serverName("files.pythonhosted.org"))
        #expect(TLSClientHello.inspect(hello + [1, 2, 3]) == .serverName("files.pythonhosted.org"))
        for n in [0, 1, 4, 5, hello.count - 1] { #expect(TLSClientHello.inspect(Array(hello.prefix(n))) == .needMore, "\(n)") }
        #expect(TLSClientHello.inspect(Self.clientHello(sni: nil)) == .noServerName)
        #expect(TLSClientHello.inspect(Self.clientHello(sni: "bad name")) == .noServerName)
        #expect(TLSClientHello.inspect(Array("GET / HTTP/1.1\r\n".utf8)) == .notTLS)
        #expect(TLSClientHello.inspect([0x16, 3, 1, 0xff, 0xff]) == .noServerName)
    }
}

@Suite struct TCPFlowTests {
    let guest: UInt16 = 40000, remote: UInt16 = 443

    func syn(seq: UInt32 = 1000, window: UInt16 = 65535, mss: UInt16? = 1460) -> TCPSegment {
        TCPSegment(srcPort: guest, dstPort: remote, seq: seq, ack: 0, flags: .syn, window: window, mss: mss)
    }

    func seg(_ flags: TCPFlags, seq: UInt32, ack: UInt32, window: UInt16 = 65535, _ payload: [UInt8] = []) -> TCPSegment {
        TCPSegment(srcPort: guest, dstPort: remote, seq: seq, ack: ack, flags: flags, window: window, payload: payload)
    }

    /// A flow past the handshake: guest ISN 1000, ours 5000.
    func established(window: UInt16 = 65535, mss: UInt16? = 1460) -> TCPFlow {
        var f = TCPFlow(syn: syn(window: window, mss: mss), iss: 5000)
        let synAck = f.accept(now: 0)
        #expect(synAck.count == 1 && synAck[0].flags == [.syn, .ack] && synAck[0].seq == 5000 && synAck[0].ack == 1001 && synAck[0].mss == 1460)
        #expect(f.receive(seg(.ack, seq: 1001, ack: 5001, window: window), now: 0).isEmpty)
        #expect(f.state == .established)
        return f
    }

    @Test func handshakeThenDataFromTheGuest() {
        var f = established()
        let out = f.receive(seg([.ack, .psh], seq: 1001, ack: 5001, Array("hello".utf8)), now: 0)
        #expect(out.count == 1 && out[0].flags == .ack && out[0].ack == 1006)
        #expect(f.toHost == Array("hello".utf8))
        let (bytes, _) = f.takeFromGuest(3)
        #expect(bytes == Array("hel".utf8) && f.toHost == Array("lo".utf8))
    }

    @Test func outOfOrderDataIsNotTakenButAcknowledged() {
        var f = established()
        let out = f.receive(seg(.ack, seq: 1500, ack: 5001, [1, 2, 3]), now: 0)
        #expect(f.toHost.isEmpty && out.count == 1 && out[0].ack == 1001)
    }

    @Test func sendsWithinTheGuestsWindowAndMSS() {
        var f = established(window: 3000, mss: 1000)
        let out = f.send([UInt8](repeating: 7, count: 5000), now: 0)
        #expect(out.map(\.payload.count) == [1000, 1000, 1000])
        #expect(out.map(\.seq) == [5001, 6001, 7001])
        // The guest acknowledges two segments; two more fit.
        let more = f.receive(seg(.ack, seq: 1001, ack: 7001, window: 3000), now: 0.01)
        #expect(more.map(\.payload.count) == [1000, 1000])
        #expect(more.last?.flags.contains(.psh) == true)
    }

    @Test func resendsWhatWasNotAcknowledged() {
        var f = established()
        _ = f.send([1, 2, 3], now: 0)
        #expect(f.tick(now: 0.1).isEmpty)
        let again = f.tick(now: 0.25)
        #expect(again.count == 1 && again[0].seq == 5001 && again[0].payload == [1, 2, 3])
        _ = f.receive(seg(.ack, seq: 1001, ack: 5004), now: 0.3)
        #expect(f.tick(now: 10).isEmpty)
    }

    @Test func givesUpAfterTooManyRetries() {
        var f = established()
        _ = f.send([1], now: 0)
        var t = 0.0, last: [TCPSegment] = []
        for _ in 0..<40 { t += 5; last = f.tick(now: t); if f.state == .closed { break } }
        #expect(f.state == .closed && f.reset && last.first?.flags.contains(.rst) == true)
    }

    @Test func resendsTheSynAckWhenTheGuestResendsItsSyn() {
        var f = TCPFlow(syn: syn(), iss: 5000)
        #expect(f.receive(syn(), now: 0).isEmpty)  // not accepted yet
        _ = f.accept(now: 0)
        let again = f.receive(syn(), now: 0.1)
        #expect(again.count == 1 && again[0].flags == [.syn, .ack])
    }

    @Test func closesBothWays() {
        var f = established()
        _ = f.receive(seg([.fin, .ack], seq: 1001, ack: 5001), now: 0)
        #expect(f.guestClosed && !f.isFinished)
        let fin = f.closeFromHost(now: 0)
        #expect(fin.count == 1 && fin[0].flags.contains(.fin) && fin[0].seq == 5001 && fin[0].ack == 1002)
        _ = f.receive(seg(.ack, seq: 1002, ack: 5002), now: 0)
        #expect(f.isFinished)
    }

    @Test func hostCloseWaitsForBufferedData() {
        var f = established(window: 2)
        let out = f.send([1, 2, 3, 4], now: 0) + f.closeFromHost(now: 0)
        #expect(out.map(\.payload.count) == [2] && !out.contains { $0.flags.contains(.fin) })
        let rest = f.receive(seg(.ack, seq: 1001, ack: 5003, window: 10), now: 0)
        #expect(rest.map(\.payload) == [[3, 4], []] && rest.last?.flags.contains(.fin) == true)
    }

    @Test func resetFromTheGuestCloses() {
        var f = established()
        _ = f.receive(seg(.rst, seq: 1001, ack: 0), now: 0)
        #expect(f.state == .closed && f.reset && f.isFinished)
    }

    @Test func refusingASynSendsReset() {
        var f = TCPFlow(syn: syn(), iss: 5000)
        let r = f.abort()
        #expect(r.count == 1 && r[0].flags == [.rst, .ack] && r[0].ack == 1001)
    }

    @Test func fullReceiveBufferShutsTheWindowAndReopensIt() {
        var f = established()
        let chunk = [UInt8](repeating: 1, count: 1460)
        var seq: UInt32 = 1001
        var lastAck: TCPSegment?
        while f.toHost.count < TCPFlow.receiveCapacity {
            lastAck = f.receive(seg(.ack, seq: seq, ack: 5001, chunk), now: 0).last
            seq = lastAck!.ack
        }
        #expect(lastAck?.window == 0)
        let (bytes, update) = f.takeFromGuest(65536)
        #expect(bytes.count == 65536 && update.count == 1 && update[0].window > 0)
    }

    @Test func probesAShutWindow() {
        var f = established(window: 0)
        #expect(f.send([1, 2, 3], now: 0).isEmpty)
        let probe = f.tick(now: 1)
        #expect(probe.count == 1 && probe[0].payload == [1] && probe[0].seq == 5001)
    }

    @Test func aSlowReaderIsNeverReset() {
        var f = established(window: 0)
        _ = f.send([1, 2, 3], now: 0)
        var t = 0.0
        for _ in 0..<200 {
            t += 5
            for p in f.tick(now: t) { #expect(!p.flags.contains(.rst)) }
            // Linux drops the probe and repeats its ACK with the window still shut.
            _ = f.receive(seg(.ack, seq: 1001, ack: 5001, window: 0), now: t)
        }
        #expect(f.state == .established)
        let resumed = f.receive(seg(.ack, seq: 1001, ack: 5001, window: 100), now: t)
        #expect(resumed.first?.payload == [1, 2, 3])
    }

    @Test func aZeroMSSCannotStallTheSender() {
        var f = TCPFlow(syn: syn(mss: 0), iss: 5000)
        _ = f.accept(now: 0)
        _ = f.receive(seg(.ack, seq: 1001, ack: 5001), now: 0)
        let out = f.send([UInt8](repeating: 1, count: 2000), now: 0)
        #expect(!out.isEmpty && out.allSatisfy { !$0.payload.isEmpty })
        #expect(out.reduce(0) { $0 + $1.payload.count } == 2000)
    }

    @Test func sequenceNumbersWrap() {
        var f = TCPFlow(syn: syn(seq: UInt32.max - 1), iss: UInt32.max)
        _ = f.accept(now: 0)
        _ = f.receive(seg(.ack, seq: UInt32.max, ack: 0), now: 0)
        #expect(f.state == .established)
        let out = f.receive(seg(.ack, seq: UInt32.max, ack: 0, [1, 2]), now: 0)
        #expect(out.last?.ack == 1 && f.toHost == [1, 2])
        let data = f.send([9], now: 0)
        #expect(data.first?.seq == 0)
    }
}

@Suite struct BridgeTests {
    let mac = MACAddress48.local(0x42)

    @Test func staticAddressParsing() throws {
        let h = try IPv4Host.parse("192.168.1.50/24")
        #expect(h.address == ip("192.168.1.50") && h.prefix == 24 && h.subnet.description == "192.168.1.0/24")
        try h.checkGateway(ip("192.168.1.1"))
        for bad in ["192.168.1.0/24", "192.168.1.255/24", "192.168.1.50", "192.168.1.50/31", "192.168.1.50/7", "x/24"] {
            #expect(throws: HakoError.self, "\(bad)") { try IPv4Host.parse(bad) }
        }
        for gw in ["192.168.2.1", "192.168.1.50", "192.168.1.0", "192.168.1.255"] {
            #expect(throws: HakoError.self, "\(gw)") { try h.checkGateway(ip(gw)) }
        }
    }

    @Test func onlyTheGuestsOwnMACAndAddressGoOut() {
        let mine = ip("192.168.1.50"), other = MACAddress48.local(0x43)
        func arp(_ m: MACAddress48, _ sip: String) -> [UInt8] {
            let a = ARPPacket(op: ARPPacket.request, senderMAC: m, senderIP: ip(sip), targetMAC: MACAddress48([0, 0, 0, 0, 0, 0])!, targetIP: ip("192.168.1.1"))
            return EthernetFrame.build(dst: .broadcast, src: mac, type: EtherType.arp, payload: a.bytes)
        }
        #expect(BridgeFilter.allowsOutbound(udpFrame(from: mac, to: .broadcast, "192.168.1.50", "192.168.1.1"), mac: mac, ip: mine))
        #expect(BridgeFilter.allowsOutbound(arp(mac, "192.168.1.50"), mac: mac, ip: mine))
        // IPv6 (a router advertisement would come this way), and DHCP in either role.
        #expect(!BridgeFilter.allowsOutbound(EthernetFrame.build(dst: .broadcast, src: mac, type: 0x86dd, payload: [0x60]), mac: mac, ip: mine))
        for (sp, dp): (UInt16, UInt16) in [(67, 68), (68, 67), (5000, 67), (5000, 68)] {
            let u = UDPDatagram.build(src: mine, dst: 0xffff_ffff, srcPort: sp, dstPort: dp, payload: [1])
            let f = EthernetFrame.build(dst: .broadcast, src: mac, type: EtherType.ipv4, payload: IPv4Packet.build(src: mine, dst: 0xffff_ffff, proto: IPProto.udp, payload: u))
            #expect(!BridgeFilter.allowsOutbound(f, mac: mac, ip: mine), "\(sp)->\(dp)")
        }
        #expect(!BridgeFilter.allowsOutbound(udpFrame(from: other, to: .broadcast, "192.168.1.50", "192.168.1.1"), mac: mac, ip: mine))
        #expect(!BridgeFilter.allowsOutbound(udpFrame(from: mac, to: .broadcast, "192.168.1.51", "192.168.1.1"), mac: mac, ip: mine))
        #expect(!BridgeFilter.allowsOutbound(arp(mac, "192.168.1.1"), mac: mac, ip: mine))
        #expect(!BridgeFilter.allowsOutbound(arp(other, "192.168.1.50"), mac: mac, ip: mine))
        #expect(!BridgeFilter.allowsOutbound(udpFrame(from: mac, to: .broadcast, "192.168.1.50", "192.168.1.1"), mac: mac, ip: nil))
        #expect(!BridgeFilter.allowsOutbound(EthernetFrame.build(dst: .broadcast, src: mac, type: 0x88cc, payload: [1]), mac: mac, ip: mine))
    }

    /// A server reply as a router would send it.
    func serverReply(_ type: DHCP.MessageType, xid: UInt32, to chaddr: MACAddress48, yiaddr: String, options extra: [UInt8] = []) -> [UInt8] {
        var b: [UInt8] = [2, 1, 6, 0]
        b.put32(xid); b.put16(0); b.put16(0)
        b.put32(0); b.put32(ip(yiaddr)); b.put32(0); b.put32(0)
        b += chaddr.bytes + [UInt8](repeating: 0, count: 10) + [UInt8](repeating: 0, count: 192)
        b.put32(0x6382_5363)
        b += [53, 1, type.rawValue, 1, 4, 255, 255, 255, 0, 3, 4, 192, 168, 1, 1, 6, 8, 1, 1, 1, 1, 8, 8, 8, 8, 51, 4, 0, 0, 0x0e, 0x10, 54, 4, 192, 168, 1, 1]
        b += extra + [255]
        let u = UDPDatagram.build(src: ip("192.168.1.1"), dst: ip("192.168.1.50"), srcPort: 67, dstPort: 68, payload: b)
        return EthernetFrame.build(dst: chaddr, src: MACAddress48.local(1), type: EtherType.ipv4,
                                   payload: IPv4Packet.build(src: ip("192.168.1.1"), dst: ip("192.168.1.50"), proto: IPProto.udp, payload: u))
    }

    @Test func readsALease() throws {
        let r = try #require(DHCP.reply(serverReply(.ack, xid: 77, to: mac, yiaddr: "192.168.1.50"), mac: mac))
        #expect(r.type == .ack && r.xid == 77)
        #expect(r.lease == DHCP.Lease(address: ip("192.168.1.50"), prefix: 24, router: ip("192.168.1.1"), dns: [ip("1.1.1.1"), ip("8.8.8.8")], seconds: 3600, server: ip("192.168.1.1")))
    }

    @Test func leaseValidation() {
        func lease(_ a: String, _ p: Int, router: String? = "192.168.1.1", dns: [String] = ["192.168.1.1"]) -> DHCP.Lease {
            DHCP.Lease(address: ip(a), prefix: p, router: router.map(ip), dns: dns.map(ip), seconds: 3600, server: ip("192.168.1.1"))
        }
        #expect(lease("192.168.1.50", 24).validated() == lease("192.168.1.50", 24))
        let noTime = DHCP.Lease(address: ip("192.168.1.50"), prefix: 24, router: nil, dns: [], seconds: 0, server: ip("192.168.1.1"))
        #expect(noTime.validated()?.seconds == 3600)
        for (a, p) in [("0.0.0.0", 24), ("255.255.255.255", 24), ("127.0.0.5", 8), ("224.0.0.9", 24), ("192.168.1.0", 24), ("192.168.1.255", 24), ("192.168.1.50", 31), ("192.168.1.50", 4)] {
            #expect(lease(a, p).validated() == nil, "\(a)/\(p)")
        }
        #expect(lease("192.168.1.50", 24, router: "10.0.0.1").validated()?.router == nil)
        #expect(lease("192.168.1.50", 24, router: "192.168.1.50").validated()?.router == nil)
        #expect(lease("192.168.1.50", 24, dns: ["0.0.0.0", "127.0.0.1", "224.0.0.251", "1.1.1.1"]).validated()?.dns == [ip("1.1.1.1")])
    }

    @Test func ignoresRepliesForOthersAndMalformedOnes() {
        #expect(DHCP.reply(serverReply(.ack, xid: 1, to: MACAddress48.local(0x99), yiaddr: "192.168.1.50"), mac: mac) == nil)
        #expect(DHCP.reply(udpFrame(from: macA, to: mac, "192.168.1.1", "192.168.1.50"), mac: mac) == nil)
        // A non-contiguous mask; then every truncation.
        #expect(DHCP.reply(serverReply(.ack, xid: 1, to: mac, yiaddr: "192.168.1.50", options: [1, 4, 255, 0, 255, 0]), mac: mac) == nil)
        let good = serverReply(.ack, xid: 1, to: mac, yiaddr: "192.168.1.50")
        for n in stride(from: 0, through: good.count, by: 7) { _ = DHCP.reply(Array(good.prefix(n)), mac: mac) }
    }

    @Test func buildsBroadcastRequests() throws {
        let f = DHCP.frame(.request, xid: 0xabcd, mac: mac, requested: ip("192.168.1.50"), server: ip("192.168.1.1"), hostname: "hako-x")
        let eth = try #require(EthernetFrame(f))
        let p = try #require(IPv4Packet(eth.payload))
        let u = try #require(UDPDatagram(p.payload))
        #expect(eth.dst == .broadcast && eth.src == mac && p.src == 0 && p.dst == 0xffff_ffff && u.srcPort == 68 && u.dstPort == 67)
        #expect(u.payload.u32(4) == 0xabcd && u.payload.mac(28) == mac && u.payload.u32(236) == 0x6382_5363)
        #expect(Checksum.finish(Checksum.add(u.payload.count > 0 ? p.payload : [], to: Checksum.pseudo(src: 0, dst: 0xffff_ffff, proto: IPProto.udp, length: p.payload.count))) == 0)
    }
}
