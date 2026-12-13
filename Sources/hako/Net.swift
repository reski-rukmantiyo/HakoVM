import ArgumentParser
import Containerization
import ContainerizationExtras
import Darwin
import Foundation
import HakoCore
import vmnet
import XPC

// Named networks. Each one is held by a background `hako _net-hold NAME`
// process, which also hands out the guest addresses. A VM process connects to
// the holder's socket, gets an address, and keeps the connection open for the
// VM's life: the address goes back to the pool when the connection closes,
// which a crash does too.
//
// A NAT network is a vmnet shared-mode network. The holder creates it and
// sends its serialization; vmnet_network_create_with_serialization rebuilds it
// in the VM's process, so no XPC connection is needed. The VM's process starts
// its own interface on it and relays frames through `BridgeFilter` (VmnetPort),
// so a guest cannot answer ARP for the gateway or send from a neighbour's address.
//
// An internal network is a userspace switch in the holder (SwitchPlane). The
// holder sends the VM one end of a datagram socket pair with the reply and
// keeps the other end as the VM's port.

enum Networks {
    /// Not `run/net-NAME.*`: a sandbox named `net-NAME` would own those names.
    static let dir = Env.runDir.appending(path: "net")

    static func path(_ name: String, _ ext: String) throws -> String {
        try NetName.validate(name)
        return dir.appending(path: "\(name).\(ext)").path
    }

    static func socketPath(_ name: String) throws -> String {
        let p = try path(name, "sock")
        guard p.utf8.count < 100 else { throw HakoError("socket path \(p) is too long for a Unix socket; set HAKO_HOME to a shorter path") }
        return p
    }

    struct Meta: Codable {
        var name: String; var mode: String; var subnet: String; var pid: Int32; var created: Date
    }

    static func prepareDir() throws {
        try Holders.prepareRunDir()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Networks whose holder is alive. Files of a holder that died are removed
    /// and their names returned in `reaped`.
    static func list() -> (live: [Meta], reaped: [String]) {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        var live: [Meta] = [], reaped: [String] = []
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".json") && !f.hasPrefix(".") {
            let name = String(f.dropLast(5))
            guard let d = try? Data(contentsOf: dir.appending(path: f)), let m = try? dec.decode(Meta.self, from: d), m.name == name else { continue }
            // The files go only while this process holds the lock: a holder starting under
            // the same name waits for it (it retries for a second), so its socket is not
            // removed after it binds. Lock files stay: removing one that someone holds
            // would let a second holder start.
            let hold = open((try? path(name, "hold")) ?? "", O_RDONLY | O_CLOEXEC)
            defer { if hold >= 0 { Darwin.close(hold) } }
            // A lock file that cannot be opened for another reason (too many open files)
            // says nothing about its holder: leave that network alone.
            if hold < 0 && errno != ENOENT { live.append(m); continue }
            if hold >= 0 && flock(hold, LOCK_EX | LOCK_NB) != 0 {
                live.append(m)
            } else {
                for ext in ["json", "sock", "log"] { if let p = try? path(name, ext) { unlink(p) } }
                if hold >= 0 { flock(hold, LOCK_UN) }
                reaped.append(name)
            }
        }
        return (live.sorted { $0.name < $1.name }, reaped)
    }

    /// Serialises the creation of networks, so that two of them never pick the same subnet
    /// and two runs that need `default` at once start it once.
    static func withCreateLock<T>(_ body: () throws -> T) throws -> T {
        try prepareDir()
        let fd = open(dir.appending(path: ".create.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HakoError("could not open the lock in \(dir.path)") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw HakoError("could not lock \(dir.path)") }
        return try body()
    }

    /// Starts a holder for `name`. Call inside `withCreateLock`.
    @discardableResult
    static func start(_ name: String, subnet: IPv4Subnet?, mode: NetMode.Kind = .nat) throws -> Meta {
        let live = list().live
        if live.contains(where: { $0.name == name }) { throw HakoError("a network named \(name) already exists") }
        // The Mac's own networks too: a /24 its LAN uses would take that LAN's route.
        var used = live.compactMap { try? IPv4Subnet.parse($0.subnet) } + hostSubnets()
        if let subnet, let other = live.first(where: { (try? IPv4Subnet.parse($0.subnet))?.overlaps(subnet) == true }) {
            throw HakoError("subnet \(subnet) overlaps network \(other.name) (\(other.subnet))")
        }
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        // vmnet refuses a subnet that is still in use, e.g. by VMs left on a network
        // whose holder died. A chosen subnet then moves on to the next free one.
        for attempt in 1...8 {
            let chosen = try subnet ?? IPv4Subnet.pick(avoiding: used)
            let o = try Holders.spawnDetached([exe, "_net-hold", name, "--subnet", chosen.description, "--mode", mode.rawValue],
                                              log: try path(name, "log"), what: "network \(name)")
            guard let e = o["error"] as? String else { break }
            if subnet != nil || attempt == 8 || o["subnetInUse"] as? Bool != true { throw HakoError(e) }
            used.append(chosen)
        }
        guard let m = list().live.first(where: { $0.name == name }) else { throw HakoError("network \(name) started but wrote no metadata") }
        return m
    }

    /// IPv4 subnets of the Mac's interfaces.
    static func hostSubnets() -> [IPv4Subnet] {
        var head: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var out: [IPv4Subnet] = []
        var p = head
        while let ifa = p?.pointee {
            defer { p = ifa.ifa_next }
            guard let a = ifa.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), let m = ifa.ifa_netmask else { continue }
            let addr = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = m.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if mask.nonzeroBitCount >= 8 { out.append(IPv4Subnet(network: addr, prefix: mask.nonzeroBitCount)) }
        }
        return out
    }

    /// Asks a holder one question and returns its reply.
    static func request(_ name: String, _ req: [String: Any]) throws -> [String: Any] {
        guard let fd = try Holders.connect(path: socketPath(name)) else { throw HakoError("no network named \(name)") }
        defer { close(fd) }
        guard LineWriter(fd: fd).send(req) else { throw HakoError("network \(name) closed the connection") }
        return try readReply(fd, name: name)
    }

    static func readReply(_ fd: Int32, name: String) throws -> [String: Any] {
        let (o, fds) = try readReply(fd, name: name, accepting: 0)
        _ = fds
        return o
    }

    /// One reply line, with up to `accepting` descriptors sent along; extra ones are closed.
    static func readReply(_ fd: Int32, name: String, accepting: Int) throws -> ([String: Any], [Int32]) {
        let line: Data, fds: [Int32]
        do { (line, fds) = try FDPass.receiveLine(fd) } catch { throw HakoError("network \(name) went away before answering") }
        fds.dropFirst(accepting).forEach { close($0) }
        let kept = Array(fds.prefix(accepting))
        do {
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw HakoError("network \(name) sent a malformed reply") }
            if let e = o["error"] as? String { throw HakoError(e) }
            return (o, kept)
        } catch {
            kept.forEach { close($0) }
            throw error
        }
    }
}

/// One VM's place on a named network. The address is the VM's until `close`, or until this process exits.
final class NetLease: NetAttachment, @unchecked Sendable {
    private var fd: Int32
    /// The VM's end of an internal network's frame socket.
    private var frames: Int32
    private let lock = NSLock()
    /// For a NAT network: the filtered vmnet interface behind `nic`.
    private let port: VmnetPort?
    /// The NIC to put in the container's configuration.
    let nic: FileHandleNIC
    let dns: [String]

    private init(fd: Int32, frames: Int32 = -1, port: VmnetPort?, nic: FileHandleNIC, dns: [String] = []) {
        self.fd = fd; self.frames = frames; self.port = port; self.nic = nic; self.dns = dns
    }

    /// Joins network `mode` (`nat:NAME` or `internal:NAME`), starting `nat:default` first if it is not running.
    static func join(_ mode: NetMode, sandbox id: String) throws -> NetLease {
        let name: String
        switch mode {
        case .nat(let n), .internal(let n): name = n
        default: throw HakoError("network mode \(mode) has no shared network")
        }
        try Networks.prepareDir()
        if mode == .nat(NetMode.defaultNatName) {
            try Networks.withCreateLock {
                if !Networks.list().live.contains(where: { $0.name == name }) { try Networks.start(name, subnet: nil) }
            }
        }
        guard let fd = try Holders.connect(path: Networks.socketPath(name)) else {
            throw HakoError("no network named \(name). Create it with `hako network create \(name) --mode \(mode.kind.rawValue)`; list with `hako network ls`.")
        }
        do {
            guard LineWriter(fd: fd).send(["op": "join", "id": id, "mode": mode.kind.rawValue]) else { throw HakoError("network \(name) closed the connection") }
            let (o, fds) = try Networks.readReply(fd, name: name, accepting: 1)
            guard let addr = (o["address"] as? String).flatMap(IPv4Subnet.address), let prefix = o["prefix"] as? Int else {
                fds.forEach { Darwin.close($0) }
                throw HakoError("network \(name) sent an incomplete reply")
            }
            if case .internal = mode {
                guard let frames = fds.first, let mac = o["mac"] as? String, let m = MACAddress48(macBytes(mac)) else {
                    fds.forEach { Darwin.close($0) }
                    throw HakoError("network \(name) sent no frame socket")
                }
                do {
                    let nic = try FileHandleNIC(fd: frames, address: addr, prefix: prefix, gateway: nil, mac: m)
                    return NetLease(fd: fd, frames: frames, port: nil, nic: nic)
                } catch { Darwin.close(frames); throw error }
            }
            fds.forEach { Darwin.close($0) }
            guard let b64 = o["serialization"] as? String, let bytes = Data(base64Encoded: b64), let gw = o["gateway"] as? String else {
                throw HakoError("network \(name) sent an incomplete reply")
            }
            let dict = xpc_dictionary_create(nil, nil, 0)
            bytes.withUnsafeBytes { xpc_dictionary_set_data(dict, "networkSerialization", $0.baseAddress!, bytes.count) }
            var status: vmnet_return_t = .VMNET_FAILURE
            guard let ref = vmnet_network_create_with_serialization(dict, &status), status == .VMNET_SUCCESS else {
                throw HakoError("could not attach to network \(name) (vmnet status \(status.rawValue))")
            }
            // vmnet_network_create_with_serialization returns a retained CF object, and
            // a started interface takes its own reference: this one goes once start returns.
            defer { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(ref)).release() }
            guard let gateway = IPv4Subnet.address(gw) else { throw HakoError("network \(name) sent an incomplete reply") }
            let port = try VmnetPort(uplink: .network(ref, name), host: IPv4Host(address: addr, prefix: prefix), gateway: gateway, sandbox: id)
            return NetLease(fd: fd, port: port, nic: port.nic, dns: [gw])
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func macBytes(_ s: String) -> [UInt8] { s.split(separator: ":").compactMap { UInt8($0, radix: 16) } }

    /// Gives the address back. Call once the VM has stopped.
    func close() {
        // The interface first: no frame from this VM may go out once its address is free.
        port?.close()
        lock.withLock {
            if fd >= 0 { Darwin.close(fd); fd = -1 }
            if frames >= 0 { Darwin.close(frames); frames = -1 }
        }
    }

    /// Keeps the address until this process exits: for a VM that may still be running.
    func park() { Self.parked.withLock { $0.append(self) } }
    private static let parked = NSLockBox<[NetLease]>([])

    deinit {
        if fd >= 0 { Darwin.close(fd) }
        if frames >= 0 { Darwin.close(frames) }
    }
}

/// Network state a session holds while its VM runs: a lease on a named
/// network, or an egress gateway.
protocol NetAttachment: AnyObject, Sendable {
    /// Releases it. Call once the VM has stopped.
    func close()
    /// Keeps it until this process exits: for a VM that may still be running.
    func park()
}

/// The background process behind one named network. Not for direct use.
struct NetHold: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "_net-hold", shouldDisplay: false)
    @Argument var name: String
    @Option(name: .long) var subnet: String
    @Option(name: .long) var mode: String = "nat"

    func run() async throws {
        signal(SIGPIPE, SIG_IGN)
        let ready = LineWriter(fd: STDOUT_FILENO)
        func fail(_ message: String) -> ExitCode { ready.send(["error": message]); return ExitCode(125) }
        let holdPath: String, sockPath: String
        let subnet: IPv4Subnet
        let kind: NetMode.Kind
        do {
            holdPath = try Networks.path(name, "hold"); sockPath = try Networks.socketPath(name)
            subnet = try IPv4Subnet.parse(self.subnet)
            guard let k = NetMode.Kind(rawValue: mode), [.nat, .internal].contains(k) else { throw HakoError("unknown network mode \(mode)") }
            kind = k
        } catch { throw fail(String(describing: error)) }
        let hold = open(holdPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        var locked = false
        // A probe from `hako network ls` holds the lock for an instant, and a holder
        // that `hako network rm` stopped holds it for 200 ms before it exits.
        for _ in 0..<100 where hold >= 0 {
            if flock(hold, LOCK_EX | LOCK_NB) == 0 { locked = true; break }
            usleep(10_000)
        }
        guard locked else { throw fail("a network named \(name) already exists") }

        let serialization: Data
        let listener: Int32
        do {
            serialization = kind == .nat ? try Self.createNetwork(subnet) : Data()
        } catch {
            ready.send(["error": String(describing: error), "subnetInUse": true])
            throw ExitCode(125)
        }
        do {
            listener = try Holders.listen(sockPath)
            let meta = Networks.Meta(name: name, mode: kind.rawValue, subnet: subnet.description, pid: getpid(), created: Date())
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try enc.encode(meta).write(to: URL(fileURLWithPath: try Networks.path(name, "json")), options: .atomic)
        } catch { throw fail(String(describing: error)) }
        ready.send(["ok": true, "subnet": subnet.description])
        let devnull = open("/dev/null", O_WRONLY); dup2(devnull, STDOUT_FILENO); close(devnull)

        let holder = NetHolder(name: name, kind: kind, subnet: subnet, serialization: serialization)
        for sig in [SIGTERM, SIGINT, SIGHUP] { signal(sig, SIG_IGN) }
        let accept = Thread {
            while true {
                let fd = Darwin.accept(listener, nil, nil)
                if fd < 0 { if errno == EINTR { continue }; break }
                Task { await holder.serve(fd) }
            }
        }
        accept.start()
        while true { try? await Task.sleep(for: .seconds(3600)) }
    }

    /// Creates the vmnet network and returns the bytes of its serialization.
    /// The network lives as long as this process.
    static func createNetwork(_ subnet: IPv4Subnet) throws -> Data {
        var status: vmnet_return_t = .VMNET_FAILURE
        guard let config = vmnet_network_configuration_create(.VMNET_SHARED_MODE, &status) else {
            throw HakoError("could not configure a vmnet network (status \(status.rawValue))")
        }
        vmnet_network_configuration_disable_dhcp(config)
        var gw = in_addr(s_addr: subnet.gateway.bigEndian)
        var mask = in_addr(s_addr: (~UInt32(0) << UInt32(32 - subnet.prefix)).bigEndian)
        guard vmnet_network_configuration_set_ipv4_subnet(config, &gw, &mask) == .VMNET_SUCCESS else {
            throw HakoError("vmnet refused subnet \(subnet)")
        }
        guard let ref = vmnet_network_create(config, &status), status == .VMNET_SUCCESS else {
            throw HakoError("could not create a vmnet network on \(subnet) (status \(status.rawValue)); another network may use it")
        }
        // Kept for the life of the process: releasing it would tear the network down.
        Self.keep.withLock { $0.append(ref) }
        guard let ser = vmnet_network_copy_serialization(ref, &status), status == .VMNET_SUCCESS else {
            throw HakoError("could not serialise the vmnet network (status \(status.rawValue))")
        }
        var len = 0
        guard let p = xpc_dictionary_get_data(ser, "networkSerialization", &len) else { throw HakoError("vmnet serialisation has no data") }
        return Data(bytes: p, count: len)
    }

    static let keep = NSLockBox<[vmnet_network_ref]>([])
}

actor NetHolder {
    let name: String
    let kind: NetMode.Kind
    let subnet: IPv4Subnet
    let serialization: Data
    /// The switch, for an internal network.
    let plane: SwitchPlane?
    private var pool: AddressPool
    private var nextLease = 0
    private var stopping = false

    init(name: String, kind: NetMode.Kind, subnet: IPv4Subnet, serialization: Data) {
        self.name = name; self.kind = kind; self.subnet = subnet; self.serialization = serialization
        self.plane = kind == .internal ? SwitchPlane() : nil
        self.pool = AddressPool(subnet: subnet)
    }

    private func join() throws -> (lease: Int, address: UInt32) {
        guard !stopping else { throw HakoError("network \(name) is being removed") }
        nextLease += 1
        return (nextLease, try pool.allocate(lease: nextLease))
    }

    private func leave(_ lease: Int) { pool.release(lease: lease) }

    private func stop() throws {
        guard pool.count == 0 else {
            throw HakoError("network \(name) has \(pool.count) member(s); stop them first (`hako ps` lists sandboxes)")
        }
        stopping = true
        for ext in ["sock", "json", "log"] { if let p = try? Networks.path(name, ext) { unlink(p) } }
        Task { try? await Task.sleep(for: .milliseconds(200)); Darwin.exit(0) }
    }

    nonisolated func serve(_ fd: Int32) async {
        let out = LineWriter(fd: fd)
        defer { close(fd) }
        var lines = LineReader.lines(fd: fd, maxLine: 4096).makeAsyncIterator()
        guard let line = await lines.next(), let req = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return }
        do {
            switch req["op"] as? String {
            case "join":
                let asked = req["mode"] as? String ?? NetMode.Kind.nat.rawValue
                guard asked == kind.rawValue else {
                    throw HakoError("network \(name) is a\(kind == .internal ? "n" : "") \(kind.rawValue) network, not \(asked); use --net \(kind.rawValue):\(name)")
                }
                let (lease, addr) = try await join()
                if let plane {
                    let pair: (vm: Int32, plane: Int32)
                    do { pair = try FramePair.make() } catch { await leave(lease); throw error }
                    let mac = MACAddress48.local(addr)
                    plane.add(lease, .init(mac: mac, ip: addr), fd: pair.plane)
                    let sent = FDPass.send(fd, ["address": IPv4Subnet.format(addr), "prefix": subnet.prefix, "mac": mac.description], passing: pair.vm)
                    close(pair.vm)
                    if sent { while await lines.next() != nil {} }
                    plane.remove(lease)
                    await leave(lease)
                    return
                }
                out.send(["serialization": serialization.base64EncodedString(), "address": IPv4Subnet.format(addr),
                          "prefix": subnet.prefix, "gateway": IPv4Subnet.format(subnet.gateway)])
                // The member holds the connection for the VM's life.
                while await lines.next() != nil {}
                await leave(lease)
            case "status":
                out.send(["members": await pool.count, "subnet": subnet.description])
            case "stop":
                try await stop()
                out.send(["ok": true])
            default:
                out.send(["error": "unknown request"])
            }
        } catch {
            out.send(["error": String(describing: error)])
        }
    }
}

struct NetworkCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "network", abstract: "Create, list or remove named networks",
                                                    subcommands: [Create.self, List.self, Remove.self], defaultSubcommand: List.self)

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a named network; VMs join it with --net nat:NAME or --net internal:NAME")
        @Argument(help: "Network name (letters, digits, . - _)") var name: String
        @Option(name: .long, help: "nat: internet, the Mac, and the other VMs on it. internal: only the other VMs on it.") var mode: String = "nat"
        @Option(name: .long, help: "IPv4 subnet, e.g. 192.168.120.0/24. Default: the first free /24 from 192.168.100.0.") var subnet: String?

        func run() async throws {
            try await cli {
                try NetName.validate(name)
                guard let kind = NetMode.Kind(rawValue: mode), [.nat, .internal].contains(kind) else {
                    throw HakoError("--mode takes nat or internal, not '\(mode)'")
                }
                let subnet = try self.subnet.map(IPv4Subnet.parse)
                let m = try Networks.withCreateLock { try Networks.start(name, subnet: subnet, mode: kind) }
                print("\(m.name)\t\(m.mode)\t\(m.subnet)")
            }
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ls", abstract: "List networks with mode, subnet and member count")
        @Flag(name: .long) var json = false

        func run() async throws {
            try await cli {
                let live = Networks.list().live
                let rows: [[String: Any]] = live.map { m in
                    let members = (try? Networks.request(m.name, ["op": "status"]))?["members"] as? Int
                    return ["name": m.name, "mode": m.mode, "subnet": m.subnet, "members": members ?? -1]
                }
                if json {
                    print(String(decoding: try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]), as: UTF8.self))
                    return
                }
                var table = [["NAME", "MODE", "SUBNET", "MEMBERS"]]
                for r in rows {
                    let n = r["members"] as? Int ?? -1
                    table.append([r["name"] as? String ?? "", r["mode"] as? String ?? "", r["subnet"] as? String ?? "", n < 0 ? "?" : String(n)])
                }
                let widths = table[0].indices.map { i in table.map { $0[i].count }.max() ?? 0 }
                for r in table {
                    print(zip(r, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }.joined(separator: "  ")
                        .trimmingCharacters(in: .whitespaces))
                }
            }
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rm", abstract: "Remove a network that no VM is on")
        @Argument var name: String

        func run() async throws {
            try await cli {
                try NetName.validate(name)
                _ = try Networks.request(name, ["op": "stop"])
            }
        }
    }
}
