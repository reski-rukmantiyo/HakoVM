import ArgumentParser
import Containerization
import ContainerizationExtras
import Darwin
import Foundation
import HakoCore
import vmnet
import XPC

// Named NAT networks. Each one is a vmnet shared-mode network created and held
// by one background `hako _net-hold NAME` process, which also hands out the
// guest addresses. A VM process connects to the holder's socket, gets the
// network's serialization and an address, and keeps the connection open for
// the VM's life: the address goes back to the pool when the connection
// closes, which a crash does too.
//
// vmnet_network_create_with_serialization rebuilds the network in the VM's
// process from the serialization's bytes, so no XPC connection is needed.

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
            if Holders.lockHeld((try? path(name, "hold")) ?? "") == true {
                live.append(m)
            } else {
                // Lock files stay: removing one that someone holds would let a second holder start.
                for ext in ["json", "sock", "log"] { if let p = try? path(name, ext) { unlink(p) } }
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
    static func start(_ name: String, subnet: IPv4Subnet?) throws -> Meta {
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
            let o = try Holders.spawnDetached([exe, "_net-hold", name, "--subnet", chosen.description], log: try path(name, "log"), what: "network \(name)")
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
        guard let fd = try Holders.connect(path: socketPath(name)) else { throw HakoError("no NAT network named \(name)") }
        defer { close(fd) }
        guard LineWriter(fd: fd).send(req) else { throw HakoError("network \(name) closed the connection") }
        return try readReply(fd, name: name)
    }

    static func readReply(_ fd: Int32, name: String) throws -> [String: Any] {
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var line = Data()
        var b: UInt8 = 0
        while true {
            let n = read(fd, &b, 1)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw HakoError("network \(name) went away before answering") }
            if b == 0x0A { break }
            line.append(b)
            if line.count > 1 << 16 { throw HakoError("network \(name) sent an oversized reply") }
        }
        guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw HakoError("network \(name) sent a malformed reply") }
        if let e = o["error"] as? String { throw HakoError(e) }
        return o
    }
}

/// One VM's place on a NAT network. The address is the VM's until `close`, or until this process exits.
final class NetLease: @unchecked Sendable {
    private var fd: Int32
    private let lock = NSLock()
    let network: LeasedNetwork

    private init(fd: Int32, network: LeasedNetwork) { self.fd = fd; self.network = network }

    /// Joins NAT network `name`, starting `default` first if it is not running.
    static func join(_ name: String, sandbox id: String) throws -> NetLease {
        try Networks.prepareDir()
        if name == NetMode.defaultNatName {
            try Networks.withCreateLock {
                if !Networks.list().live.contains(where: { $0.name == name }) { try Networks.start(name, subnet: nil) }
            }
        }
        guard let fd = try Holders.connect(path: Networks.socketPath(name)) else {
            throw HakoError("no NAT network named \(name). Create it with `hako network create \(name) --mode nat`; list with `hako network ls`.")
        }
        do {
            guard LineWriter(fd: fd).send(["op": "join", "id": id]) else { throw HakoError("network \(name) closed the connection") }
            let o = try Networks.readReply(fd, name: name)
            var tv = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            guard let b64 = o["serialization"] as? String, let bytes = Data(base64Encoded: b64),
                  let addr = o["address"] as? String, let prefix = o["prefix"] as? Int, let gw = o["gateway"] as? String else {
                throw HakoError("network \(name) sent an incomplete reply")
            }
            let dict = xpc_dictionary_create(nil, nil, 0)
            bytes.withUnsafeBytes { xpc_dictionary_set_data(dict, "networkSerialization", $0.baseAddress!, bytes.count) }
            var status: vmnet_return_t = .VMNET_FAILURE
            guard let ref = vmnet_network_create_with_serialization(dict, &status), status == .VMNET_SUCCESS else {
                throw HakoError("could not attach to network \(name) (vmnet status \(status.rawValue))")
            }
            let iface = VmnetNetwork.Interface(reference: ref, ipv4Address: try CIDRv4("\(addr)/\(prefix)"),
                                               ipv4Gateway: try IPv4Address(gw))
            return NetLease(fd: fd, network: LeasedNetwork(interface: iface))
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    /// Gives the address back. Call once the VM has stopped.
    func close() {
        lock.withLock {
            if fd >= 0 { Darwin.close(fd); fd = -1 }
        }
    }

    /// Keeps the address until this process exits: for a VM that may still be running.
    func park() { Self.parked.withLock { $0.append(self) } }
    private static let parked = NSLockBox<[NetLease]>([])

    deinit { if fd >= 0 { Darwin.close(fd) } }
}

/// A `Network` with one interface, allocated by a NAT network's holder.
struct LeasedNetwork: Network {
    let interface: VmnetNetwork.Interface
    func createInterface(_ id: String) throws -> Interface? { interface }
    func releaseInterface(_ id: String) throws {}
}

/// The background process behind one NAT network. Not for direct use.
struct NetHold: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "_net-hold", shouldDisplay: false)
    @Argument var name: String
    @Option(name: .long) var subnet: String

    func run() async throws {
        signal(SIGPIPE, SIG_IGN)
        let ready = LineWriter(fd: STDOUT_FILENO)
        func fail(_ message: String) -> ExitCode { ready.send(["error": message]); return ExitCode(125) }
        let holdPath: String, sockPath: String
        let subnet: IPv4Subnet
        do {
            holdPath = try Networks.path(name, "hold"); sockPath = try Networks.socketPath(name)
            subnet = try IPv4Subnet.parse(self.subnet)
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
            serialization = try Self.createNetwork(subnet)
        } catch {
            ready.send(["error": String(describing: error), "subnetInUse": true])
            throw ExitCode(125)
        }
        do {
            listener = try Holders.listen(sockPath)
            let meta = Networks.Meta(name: name, mode: NetMode.Kind.nat.rawValue, subnet: subnet.description, pid: getpid(), created: Date())
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try enc.encode(meta).write(to: URL(fileURLWithPath: try Networks.path(name, "json")), options: .atomic)
        } catch { throw fail(String(describing: error)) }
        ready.send(["ok": true, "subnet": subnet.description])
        let devnull = open("/dev/null", O_WRONLY); dup2(devnull, STDOUT_FILENO); close(devnull)

        let holder = NetHolder(name: name, subnet: subnet, serialization: serialization)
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

    nonisolated(unsafe) static let keep = NSLockBox<[vmnet_network_ref]>([])
}

actor NetHolder {
    let name: String
    let subnet: IPv4Subnet
    let serialization: Data
    private var pool: AddressPool
    private var nextLease = 0
    private var stopping = false

    init(name: String, subnet: IPv4Subnet, serialization: Data) {
        self.name = name; self.subnet = subnet; self.serialization = serialization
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
                let (lease, addr) = try await join()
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
    static let configuration = CommandConfiguration(commandName: "network", abstract: "Create, list or remove named NAT networks",
                                                    subcommands: [Create.self, List.self, Remove.self], defaultSubcommand: List.self)

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a named network; VMs join it with --net nat:NAME")
        @Argument(help: "Network name (letters, digits, . - _)") var name: String
        @Option(name: .long, help: "Network mode. Only nat is available in this version.") var mode: String = "nat"
        @Option(name: .long, help: "IPv4 subnet, e.g. 192.168.120.0/24. Default: the first free /24 from 192.168.100.0.") var subnet: String?

        func run() async throws {
            try await cli {
                try NetName.validate(name)
                guard let kind = NetMode.Kind(rawValue: mode), [.nat, .internal].contains(kind) else {
                    throw HakoError("--mode takes nat or internal, not '\(mode)'")
                }
                guard kind == .nat else { throw HakoError("network mode \(mode) is not available in this version of hako") }
                let subnet = try self.subnet.map(IPv4Subnet.parse)
                let m = try Networks.withCreateLock { try Networks.start(name, subnet: subnet) }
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
