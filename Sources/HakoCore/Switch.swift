import Foundation

/// The frame filter of an `internal` network's switch. Each port is one VM, with
/// the MAC and IPv4 address the switch gave it. A frame is forwarded only when
/// its source is that port's own MAC and address and its destination is another
/// port's; the switch answers ARP itself and drops everything else (broadcast,
/// IPv6, unknown destinations). It has no port to the Mac or the internet.
public struct SwitchTable: Sendable {
    public struct Port: Hashable, Sendable {
        public let mac: MACAddress48
        public let ip: UInt32
        public init(mac: MACAddress48, ip: UInt32) { self.mac = mac; self.ip = ip }
    }

    public enum Verdict: Equatable, Sendable {
        /// Send the frame unchanged to this port.
        case forward(Int)
        /// Send these bytes back to the port the frame came from.
        case reply([UInt8])
        case drop(String)
    }

    public private(set) var ports: [Int: Port] = [:]

    public init() {}

    public mutating func add(_ id: Int, _ port: Port) { ports[id] = port }
    public mutating func remove(_ id: Int) { ports[id] = nil }

    public func decide(_ frame: [UInt8], from id: Int) -> Verdict {
        guard let me = ports[id] else { return .drop("unknown port") }
        guard let eth = EthernetFrame(frame) else { return .drop("short frame") }
        guard eth.src == me.mac else { return .drop("source MAC \(eth.src) is not the port's") }
        switch eth.type {
        case EtherType.arp:
            guard let arp = ARPPacket(eth.payload) else { return .drop("malformed ARP") }
            guard arp.senderMAC == me.mac, arp.senderIP == me.ip else { return .drop("ARP from a spoofed sender") }
            guard arp.op == ARPPacket.request else { return .drop("ARP reply from a guest") }
            guard let (_, target) = ports.first(where: { $0.key != id && $0.value.ip == arp.targetIP }) else {
                return .drop("ARP for an unknown address")
            }
            let answer = ARPPacket(op: ARPPacket.reply, senderMAC: target.mac, senderIP: target.ip, targetMAC: me.mac, targetIP: me.ip)
            return .reply(EthernetFrame.build(dst: me.mac, src: target.mac, type: EtherType.arp, payload: answer.bytes))
        case EtherType.ipv4:
            guard let ip = IPv4Packet(eth.payload) else { return .drop("malformed IPv4") }
            guard ip.src == me.ip else { return .drop("source address \(IPv4Subnet.format(ip.src)) is not the port's") }
            guard let (to, _) = ports.first(where: { $0.key != id && $0.value.mac == eth.dst && $0.value.ip == ip.dst }) else {
                return .drop("no port for \(eth.dst) \(IPv4Subnet.format(ip.dst))")
            }
            return .forward(to)
        default:
            return .drop("ethertype \(String(format: "0x%04x", eth.type))")
        }
    }
}
