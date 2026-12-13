import Darwin
import Dispatch
import Foundation
import HakoCore
import vmnet

// A vmnet interface in the VM's process, relayed to the guest's NIC through
// `BridgeFilter`: only frames from the guest's own MAC and address go out, no
// IPv6, no DHCP from the guest. Two uplinks use it:
//
// - `--net bridged:IFACE`: a bridged-mode interface on the Mac's IFACE. No root
//   helper is needed: vmnet accepts bridged mode from a process with the
//   virtualization entitlement. hako takes the guest's address by DHCP (or uses
//   `--ip`) and renews the lease while the VM runs.
// - `--net nat:NAME`: an interface on the holder's shared network, with the
//   address the holder allocated. Without the filter, a guest could answer ARP
//   for the gateway and sit between the other VMs on the network and the internet.

final class VmnetPort: NetAttachment, @unchecked Sendable {
    enum Uplink {
        case bridged(String)
        /// A shared network rebuilt from the holder's serialization, and its name.
        case network(vmnet_network_ref, String)
    }

    let interface: String
    let mac: MACAddress48
    private(set) var nic: FileHandleNIC! = nil
    private(set) var dns: [String] = []
    /// The address and where it came from, for the boot notes.
    private(set) var summary = ""

    private let ref: interface_ref
    private let queue = DispatchQueue(label: "hako.bridge")
    private let vmFD: Int32, planeFD: Int32
    private let maxPacket: Int
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var stopped = false
    /// Set under `writeLock` before vmnet is stopped: no write may follow.
    private var vmnetStopped = false
    /// When the current lease runs out without a renewal.
    private var expiry: DispatchTime?
    /// The guest's address once it has one: the only IPv4 source let out.
    private var ip: UInt32?
    private var lease: DHCP.Lease?
    private var waitingXid: UInt32?
    private var replies: [DHCP.Reply] = []
    private let replyArrived = DispatchSemaphore(value: 0)
    private var renewal: DispatchSourceTimer?
    private let writerDone = DispatchSemaphore(value: 0)
    private let hostname: String

    /// Interfaces vmnet can bridge to.
    static func bridgeable() -> [String] {
        guard let list = vmnet_copy_shared_interface_list() else { return [] }
        return (0..<xpc_array_get_count(list)).compactMap { xpc_array_get_string(list, $0).map { String(cString: $0) } }
    }

    /// `host` nil means DHCP, for a bridged uplink only.
    init(uplink: Uplink, host: IPv4Host?, gateway: UInt32?, sandbox: String) throws {
        let name: String, what: String
        let desc = xpc_dictionary_create(nil, nil, 0)
        switch uplink {
        case .bridged(let iface):
            let ifaces = Self.bridgeable()
            guard ifaces.contains(iface) else {
                throw HakoError("cannot bridge to \(iface): vmnet bridges \(ifaces.isEmpty ? "no interface on this Mac" : ifaces.joined(separator: ", ")). `networksetup -listallhardwareports` says which is which.")
            }
            name = iface; what = "a bridged interface on \(iface)"
            xpc_dictionary_set_uint64(desc, vmnet_operation_mode_key, UInt64(operating_modes_t.VMNET_BRIDGED_MODE.rawValue))
            xpc_dictionary_set_string(desc, vmnet_shared_interface_name_key, iface)
        case .network(_, let n):
            precondition(host != nil, "a shared network's address comes from its holder")
            name = n; what = "an interface on network \(n)"
            xpc_dictionary_set_bool(desc, vmnet_allocate_mac_address_key, true)
        }
        interface = name
        hostname = "hako-" + String(sandbox.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }.prefix(50))

        let started = DispatchSemaphore(value: 0)
        let result = NSLockBox<(vmnet_return_t, String?, Int)>((.VMNET_FAILURE, nil, 1514))
        let handler: vmnet_start_interface_completion_handler_t = { status, params in
            let mac = params.flatMap { xpc_dictionary_get_string($0, vmnet_mac_address_key) }.map { String(cString: $0) }
            let maxPacket = params.map { Int(xpc_dictionary_get_uint64($0, vmnet_max_packet_size_key)) } ?? 1514
            result.withLock { $0 = (status, mac, maxPacket) }
            started.signal()
        }
        let started_: interface_ref?
        switch uplink {
        case .bridged: started_ = vmnet_start_interface(desc, queue, handler)
        case .network(let net, _): started_ = vmnet_interface_start_with_network(net, desc, queue, handler)
        }
        guard let ref = started_ else { throw HakoError("vmnet refused \(what)") }
        guard started.wait(timeout: .now() + 10) == .success else {
            _ = vmnet_stop_interface(ref, queue) { _ in }
            throw HakoError("vmnet did not start \(what) within 10 s")
        }
        let (status, macText, maxPacket) = result.withLock { $0 }
        guard status == .VMNET_SUCCESS, let macText,
              let mac = MACAddress48(macText.split(separator: ":").compactMap { UInt8($0, radix: 16) }) else {
            _ = vmnet_stop_interface(ref, queue) { _ in }
            throw HakoError("vmnet refused \(what) (status \(status.rawValue))")
        }
        self.ref = ref; self.mac = mac; self.maxPacket = max(1514, maxPacket)
        let pair: (vm: Int32, plane: Int32)
        do { pair = try FramePair.make() } catch { _ = vmnet_stop_interface(ref, queue) { _ in }; throw error }
        vmFD = pair.vm; planeFD = pair.plane

        vmnet_interface_set_event_callback(ref, .VMNET_INTERFACE_PACKETS_AVAILABLE, queue) { [weak self] _, _ in self?.drain() }
        let writer = Thread { [self] in writeLoop() }
        writer.name = "vmnet \(name)"
        writer.start()

        do {
            let gw: UInt32?, address: IPv4Host
            if let host {
                address = host; gw = gateway
                dns = gateway.map { [IPv4Subnet.format($0)] } ?? []
                summary = "\(host) on \(name) (static)"
            } else {
                let l = try obtainLease()
                lease = l
                address = IPv4Host(address: l.address, prefix: l.prefix); gw = l.router
                dns = (l.dns.isEmpty ? l.router.map { [$0] } ?? [] : l.dns).map(IPv4Subnet.format)
                summary = "\(address) on \(name) (DHCP from \(IPv4Subnet.format(l.server)))"
                scheduleRenewal(l)
            }
            lock.withLock { ip = address.address }
            nic = try FileHandleNIC(fd: vmFD, address: address.address, prefix: address.prefix, gateway: gw, mac: mac)
        } catch {
            close()
            throw error
        }
    }

    // MARK: frames

    static let batch = 32
    /// Receive buffers for `drain`, which only ever runs on `queue`.
    private lazy var readBuffer = UnsafeMutableRawPointer.allocate(byteCount: Self.batch * maxPacket, alignment: 16)
    private lazy var iovs = UnsafeMutablePointer<iovec>.allocate(capacity: Self.batch)
    private lazy var descs = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: Self.batch)

    /// vmnet to the guest. DHCP replies for hako's own exchange stop here.
    private func drain() {
        while true {
            for i in 0..<Self.batch {
                iovs[i] = iovec(iov_base: readBuffer + i * maxPacket, iov_len: maxPacket)
                descs[i] = vmpktdesc(vm_pkt_size: maxPacket, vm_pkt_iov: iovs + i, vm_pkt_iovcnt: 1, vm_flags: 0)
            }
            var n = Int32(Self.batch)
            guard vmnet_read(ref, descs, &n) == .VMNET_SUCCESS, n > 0 else { return }
            for i in 0..<Int(n) {
                let size = min(descs[i].vm_pkt_size, maxPacket)
                let f = [UInt8](UnsafeRawBufferPointer(start: readBuffer + i * maxPacket, count: size))
                // Only frames for this guest: if vmnet floods unicast, peers' traffic stops here.
                guard let eth = EthernetFrame(f), eth.dst == mac || eth.dst.bytes[0] & 1 == 1 else { continue }
                if let r = DHCP.reply(f, mac: mac), consume(r) { continue }
                lock.withLock {
                    guard !stopped else { return }
                    _ = f.withUnsafeBytes { send(planeFD, $0.baseAddress, $0.count, MSG_DONTWAIT) }
                }
            }
            if n < Int32(Self.batch) { return }
        }
    }

    private func write(_ frame: [UInt8]) {
        writeLock.withLock {
            guard !vmnetStopped else { return }
            var f = frame
            f.withUnsafeMutableBytes { b in
                var iov = iovec(iov_base: b.baseAddress, iov_len: b.count)
                withUnsafeMutablePointer(to: &iov) { iovp in
                    var d = vmpktdesc(vm_pkt_size: b.count, vm_pkt_iov: iovp, vm_pkt_iovcnt: 1, vm_flags: 0)
                    var one: Int32 = 1
                    _ = vmnet_write(ref, &d, &one)
                }
            }
        }
    }

    /// The guest to vmnet, filtered.
    private func writeLoop() {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(planeFD, &buf, buf.count, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            guard n <= maxPacket else { continue }
            let frame = Array(buf[0..<n])
            let allowed = lock.withLock { () -> UInt32?? in stopped ? nil : .some(ip) }
            guard let ip = allowed else { break }
            if BridgeFilter.allowsOutbound(frame, mac: mac, ip: ip) { write(frame) }
        }
        writerDone.signal()
    }

    // MARK: DHCP

    private func consume(_ r: DHCP.Reply) -> Bool {
        lock.withLock {
            guard r.xid == waitingXid else { return false }
            replies.append(r)
            replyArrived.signal()
            return true
        }
    }

    private func exchange(_ frame: [UInt8], xid: UInt32, want: Set<DHCP.MessageType>, timeout: Double) -> DHCP.Reply? {
        lock.withLock { waitingXid = xid; replies = [] }
        defer { lock.withLock { waitingXid = nil } }
        let deadline = DispatchTime.now() + timeout
        for attempt in 0..<3 {
            write(frame)
            let until = min(deadline, .now() + timeout / 3 * Double(attempt + 1))
            while replyArrived.wait(timeout: until) == .success {
                if let r = lock.withLock({ replies.popLast() }), want.contains(r.type) { return r }
            }
        }
        return nil
    }

    private func obtainLease() throws -> DHCP.Lease {
        let xid = UInt32.random(in: 1...UInt32.max)
        guard let offer = exchange(DHCP.frame(.discover, xid: xid, mac: mac, hostname: hostname), xid: xid, want: [.offer], timeout: 9) else {
            throw HakoError("no DHCP server answered on \(interface) within 9 s. Pass --ip CIDR --gateway ADDR for a static address.")
        }
        let req = DHCP.frame(.request, xid: xid, mac: mac, requested: offer.lease.address, server: offer.lease.server, hostname: hostname)
        guard let ack = exchange(req, xid: xid, want: [.ack, .nak], timeout: 6) else {
            throw HakoError("the DHCP server on \(interface) offered \(IPv4Subnet.format(offer.lease.address)) but did not confirm it")
        }
        guard ack.type == .ack else { throw HakoError("the DHCP server on \(interface) refused the address it offered") }
        guard ack.lease.server == offer.lease.server, ack.lease.address == offer.lease.address,
              let l = ack.lease.validated() else {
            throw HakoError("the DHCP server on \(interface) sent an unusable lease (\(IPv4Subnet.format(ack.lease.address))/\(ack.lease.prefix))")
        }
        setExpiry(l)
        return l
    }

    /// Renews at half the lease time. A server that refuses only gets a warning:
    /// the guest's address cannot be changed while it runs.
    private func scheduleRenewal(_ l: DHCP.Lease, in seconds: UInt32? = nil) {
        guard l.seconds != 0, l.seconds != UInt32.max else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        t.schedule(deadline: .now() + .seconds(Int(seconds ?? max(30, l.seconds / 2))))
        t.setEventHandler { [weak self] in self?.renew() }
        let armed = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            renewal?.cancel(); renewal = t
            return true
        }
        if armed { t.resume() }
    }

    private func setExpiry(_ l: DHCP.Lease) {
        let e: DispatchTime? = l.seconds == UInt32.max ? nil : .now() + .seconds(Int(l.seconds))
        lock.withLock { expiry = e }
    }

    /// The lease is gone: the address may now be someone else's, so the guest's
    /// IPv4 stops leaving.
    private func cutOff(_ why: String) {
        let first = lock.withLock { () -> Bool in
            defer { ip = nil }
            return ip != nil
        }
        if first { warn("hako: \(why); the guest's IPv4 on \(interface) is cut off") }
    }

    private func renew() {
        guard let l = lock.withLock({ stopped ? nil : lease }) else { return }
        let xid = UInt32.random(in: 1...UInt32.max)
        let req = DHCP.frame(.request, xid: xid, mac: mac, client: l.address, hostname: hostname)
        let r = exchange(req, xid: xid, want: [.ack, .nak], timeout: 10)
        guard !lock.withLock({ stopped }) else { return }
        guard let r else {
            // Try again in a minute, or when the lease runs out if that is sooner.
            let now = DispatchTime.now()
            guard let e = lock.withLock({ expiry }) else { scheduleRenewal(l, in: 60); return }
            if now >= e {
                cutOff("the DHCP lease for \(IPv4Subnet.format(l.address)) ran out")
                return
            }
            let left = (e.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
            scheduleRenewal(l, in: UInt32(min(60, max(1, left))))
            return
        }
        if r.type == .ack, r.lease.address == l.address, let renewed = r.lease.validated() {
            lock.withLock { lease = renewed }
            setExpiry(renewed)
            scheduleRenewal(renewed)
        } else {
            cutOff("the DHCP server on \(interface) did not renew \(IPv4Subnet.format(l.address))")
        }
    }

    // MARK: lifetime

    func close() {
        let first = lock.withLock { () -> Bool in
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        lock.withLock { renewal?.cancel(); renewal = nil }
        // The writer first: wake it and wait, so no guest frame is written after this.
        shutdown(planeFD, SHUT_RDWR)
        _ = writerDone.wait(timeout: .now() + 5)
        if let l = lock.withLock({ lease }) {
            write(DHCP.frame(.release, xid: UInt32.random(in: 1...UInt32.max), mac: mac, server: l.server, client: l.address))
        }
        // A renewal still running sees this and writes nothing more.
        writeLock.withLock { vmnetStopped = true }
        vmnet_interface_set_event_callback(ref, .VMNET_INTERFACE_PACKETS_AVAILABLE, nil, nil)
        let stoppedSem = DispatchSemaphore(value: 0)
        _ = vmnet_stop_interface(ref, queue) { _ in stoppedSem.signal() }
        _ = stoppedSem.wait(timeout: .now() + 5)
        lock.withLock { Darwin.close(planeFD); Darwin.close(vmFD) }
    }

    deinit {
        readBuffer.deallocate(); iovs.deallocate(); descs.deallocate()
    }

    func park() { Self.parked.withLock { $0.append(self) } }
    private static let parked = NSLockBox<[VmnetPort]>([])
}
