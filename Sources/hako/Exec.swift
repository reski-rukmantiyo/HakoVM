import ArgumentParser
import Containerization
import ContainerizationOS
import Darwin
import Foundation

/// Wire format of `control.sock`, the socket each `hako run` serves in its run
/// directory. The client sends one request line together with its stdin,
/// stdout and stderr descriptors (SCM_RIGHTS), then control lines (`resize`,
/// `signal N`). The server answers with one reply line and closes.
struct ExecRequest: Codable {
    var argv: [String]
    var cwd: String
    var env: [String]
    var tty: Bool
}

struct ExecReply: Codable {
    var exit: Int32?
    var error: String?
}

enum UnixSocket {
    static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else { throw HakoError("socket path too long (\(bytes.count) >= \(capacity) bytes): \(path)") }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        return addr
    }

    static func open() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HakoError("socket: \(String(cString: strerror(errno)))") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    static func listen(_ path: String) throws -> Int32 {
        var addr = try address(path)
        unlink(path)
        let fd = try open()
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
            let e = String(cString: strerror(errno)); close(fd)
            throw HakoError("listen on \(path): \(e)")
        }
        return fd
    }

    static func connect(_ path: String) throws -> Int32 {
        var addr = try address(path)
        let fd = try open()
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else {
            let e = String(cString: strerror(errno)); close(fd)
            throw HakoError("connect to \(path): \(e)")
        }
        return fd
    }

    // A Darwin cmsghdr is three 32-bit fields (len, level, type) followed by the
    // payload, so an Int32 array lays out one SCM_RIGHTS message exactly.
    static func send(_ fd: Int32, _ data: Data, fds: [Int32]) throws {
        var control: [Int32] = [Int32(12 + 4 * fds.count), SOL_SOCKET, SCM_RIGHTS] + fds
        var bytes = [UInt8](data)
        let sent = bytes.withUnsafeMutableBytes { dataBuf in
            control.withUnsafeMutableBytes { ctrlBuf in
                var iov = iovec(iov_base: dataBuf.baseAddress, iov_len: dataBuf.count)
                return withUnsafeMutablePointer(to: &iov) { iovp in
                    var msg = msghdr()
                    msg.msg_iov = iovp
                    msg.msg_iovlen = 1
                    msg.msg_control = ctrlBuf.baseAddress
                    msg.msg_controllen = socklen_t(ctrlBuf.count)
                    return sendmsg(fd, &msg, 0)
                }
            }
        }
        guard sent == data.count else { throw HakoError("sendmsg: \(String(cString: strerror(errno)))") }
    }

    static func receive(_ fd: Int32) throws -> (Data, [Int32]) {
        var bytes = [UInt8](repeating: 0, count: 65536)
        var control = [Int32](repeating: 0, count: 3 + 8)
        var controlLen = 0
        let n = bytes.withUnsafeMutableBytes { dataBuf in
            control.withUnsafeMutableBytes { ctrlBuf in
                var iov = iovec(iov_base: dataBuf.baseAddress, iov_len: dataBuf.count)
                return withUnsafeMutablePointer(to: &iov) { iovp in
                    var msg = msghdr()
                    msg.msg_iov = iovp
                    msg.msg_iovlen = 1
                    msg.msg_control = ctrlBuf.baseAddress
                    msg.msg_controllen = socklen_t(ctrlBuf.count)
                    let r = recvmsg(fd, &msg, 0)
                    controlLen = Int(msg.msg_controllen)
                    return r
                }
            }
        }
        guard n > 0 else { throw HakoError("recvmsg: \(n == 0 ? "connection closed" : String(cString: strerror(errno)))") }
        var fds: [Int32] = []
        if controlLen >= 12, control[1] == SOL_SOCKET, control[2] == SCM_RIGHTS {
            fds = Array(control[3..<(3 + (Int(control[0]) - 12) / 4)])
        }
        return (Data(bytes[0..<n]), fds)
    }
}

/// Blocking newline-delimited reader over a socket.
final class LineReader: @unchecked Sendable {
    let fd: Int32
    var buffer: Data
    init(_ fd: Int32, initial: Data = Data()) { self.fd = fd; buffer = initial }

    func next() -> String? {
        while true {
            if let i = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self)
                buffer = Data(buffer[(i + 1)...])
                return line
            }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}

func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { buf in
        var off = 0
        while off < buf.count {
            let n = write(fd, buf.baseAddress! + off, buf.count - off)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            off += n
        }
        return true
    }
}

/// Guest output to a descriptor the client passed. A failed write never
/// throws: a client that went away must not take the sandbox down with it.
/// It calls `onBroken` once instead, the way a closed pipe sends SIGPIPE,
/// and drops later output.
final class DescriptorWriter: Writer, @unchecked Sendable {
    let fd: Int32
    let onBroken: @Sendable () -> Void
    private let broken = Locked(false)
    init(_ fd: Int32, onBroken: @escaping @Sendable () -> Void) { self.fd = fd; self.onBroken = onBroken }
    func write(_ data: Data) throws {
        guard !broken.get(), !writeAll(fd, data) else { return }
        broken.set(true)
        onBroken()
    }
    func close() throws {}
}

/// Client stdin as a stream. `stop()` detaches it so the server never reads
/// the client's terminal after the guest process ends.
final class DescriptorReader: ReaderStream, @unchecked Sendable {
    let handle: FileHandle
    private let lock = NSLock()
    private var cont: AsyncStream<Data>.Continuation?
    init(_ fd: Int32) { handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false) }

    func stream() -> AsyncStream<Data> {
        AsyncStream { cont in
            lock.withLock { self.cont = cont }
            handle.readabilityHandler = { [weak self] h in
                let data = h.availableData
                if data.isEmpty { self?.stop() } else { cont.yield(data) }
            }
        }
    }

    func stop() {
        handle.readabilityHandler = nil
        lock.withLock { cont?.finish(); cont = nil }
    }
}

/// Serves `hako exec` for one running sandbox.
final class ControlServer: @unchecked Sendable {
    let path: String
    private let listenFD: Int32
    private let source: DispatchSourceRead

    init(path: String, container: LinuxContainer, allCapabilities: Bool) throws {
        // A client that disconnects mid-write must cost an EPIPE, not the VM.
        signal(SIGPIPE, SIG_IGN)
        self.path = path
        listenFD = try UnixSocket.listen(path)
        let fd = listenFD
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        source.setEventHandler {
            let conn = accept(fd, nil, nil)
            guard conn >= 0 else { return }
            Thread.detachNewThread {
                ControlServer.serve(conn, container: container, allCapabilities: allCapabilities)
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    func stop() {
        source.cancel()
        unlink(path)
    }

    private static func serve(_ conn: Int32, container: LinuxContainer, allCapabilities: Bool) {
        var fds: [Int32] = []
        defer { close(conn); fds.forEach { close($0) } }
        func reply(_ r: ExecReply) {
            _ = writeAll(conn, (try! JSONEncoder().encode(r)) + Data("\n".utf8))
        }
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(conn, &uid, &gid) == 0, uid == getuid() else { return reply(.init(error: "permission denied")) }
        let lines: LineReader
        let req: ExecRequest
        do {
            let (first, received) = try UnixSocket.receive(conn)
            fds = received
            lines = LineReader(conn, initial: first)
            guard let line = lines.next() else { throw HakoError("no request") }
            req = try JSONDecoder().decode(ExecRequest.self, from: Data(line.utf8))
            guard fds.count == 3 else { throw HakoError("expected 3 descriptors, got \(fds.count)") }
        } catch {
            return reply(.init(error: "bad request: \(error)"))
        }

        let stdin = DescriptorReader(fds[0])
        let done = DispatchSemaphore(value: 0)
        let result = Locked(ExecReply())
        let tty = req.tty
        let stdoutFD = fds[1], stderrFD = fds[2], ttyFD = fds[0]
        let running = Locked<LinuxProcess?>(nil)
        let id = "exec-\(UUID().uuidString.prefix(8).lowercased())"
        let signal: @Sendable (Int32) -> Void = { sig in
            Task { await signalGroup(sig, leader: running.get(), container: container) }
        }
        let onBroken: @Sendable () -> Void = { signal(SIGPIPE) }
        let out = DescriptorWriter(stdoutFD, onBroken: onBroken), err = DescriptorWriter(stderrFD, onBroken: onBroken)
        Task.detached {
            do {
                let proc = try await container.exec(id) { p in
                    p.arguments = req.argv
                    p.workingDirectory = req.cwd
                    p.environmentVariables += req.env
                    if allCapabilities { p.capabilities = .allCapabilities }
                    p.terminal = tty
                    p.stdin = stdin
                    p.stdout = out
                    if !tty { p.stderr = err }
                }
                running.set(proc)
                try await proc.start()
                trace("exec \(id) pid \(proc.pid) started: \(req.argv)")
                if tty, let size = try? Terminal(descriptor: ttyFD, setInitState: false).size {
                    try? await proc.resize(to: size)
                }
                let finished = Locked(false)
                // Blocking reads stay on their own thread, off the cooperative pool.
                Thread.detachNewThread {
                    while let line = lines.next() {
                        let parts = line.split(separator: " ")
                        if parts.first == "resize", let size = try? Terminal(descriptor: ttyFD, setInitState: false).size {
                            Task { try? await proc.resize(to: size) }
                        } else if parts.first == "signal", parts.count == 2, let sig = Int32(parts[1]), [SIGINT, SIGTERM, SIGHUP].contains(sig) {
                            signal(sig)
                        }
                    }
                    // Client gone before the process ended: end the process too.
                    if !finished.get() { signal(SIGHUP) }
                }
                let status = try await proc.wait()
                finished.set(true)
                stdin.stop()
                _ = await withDeadline(3, { try await proc.delete() }, onExpire: {})
                result.set(ExecReply(exit: status.exitCode))
            } catch {
                stdin.stop()
                result.set(ExecReply(error: "\(error)"))
            }
            done.signal()
        }
        done.wait()
        reply(result.get())
        shutdown(conn, SHUT_RDWR)
    }

    /// Signals the exec's whole process group, the way a terminal signals its
    /// foreground group. Signalling only the leader is not enough: when `sh -c`
    /// forks its command and the client's pipe breaks, the child keeps writing,
    /// vminitd's relay loop spins on output nobody reads, and no new guest
    /// process can start. vmexec `setsid`s every exec, so the leader's pid
    /// (VM-level, as `LinuxProcess.pid` reports it) is also its group id, and
    /// the agent's raw kill RPC takes a negative pid without starting anything.
    static func signalGroup(_ sig: Int32, leader: LinuxProcess?, container: LinuxContainer) async {
        guard let pid = leader?.pid, pid > 0 else { return }
        let ok = await withDeadline(5, {
            let agent = try await container.withVirtualMachineInstance { try await $0.dialAgent() }
            defer { Task { try? await agent.close() } }
            return try await agent.kill(pid: -pid, signal: sig)
        }, onExpire: {})
        trace("signal \(sig) to group \(pid): \(ok.map(String.init) ?? "timeout")")
    }
}

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func get() -> T { lock.withLock { value } }
    func set(_ v: T) { lock.withLock { value = v } }
}

/// Run a command inside an already running sandbox.
struct Exec: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run a command in a running sandbox (see `hako ls`)")
    @Option(name: .long) var cwd: String = "/"
    @Option(name: .long, help: "KEY=VALUE for the guest process, repeatable") var env: [String] = []
    @Flag(name: [.customShort("t"), .long], help: "Attach this terminal to the command (interactive shell)") var tty = false
    @Argument(help: "Sandbox name from `hako ls`, or a unique prefix") var name: String
    @Argument(parsing: .captureForPassthrough) var command: [String] = ["/bin/sh"]

    func validate() throws {
        if tty && isatty(STDIN_FILENO) == 0 { throw ValidationError("--tty needs an interactive terminal on stdin") }
    }

    func run() throws {
        let sock = try Self.socketPath(for: name)
        let fd = try UnixSocket.connect(sock)
        var argv = command.first == "--" ? Array(command.dropFirst()) : command
        if argv.isEmpty { argv = ["/bin/sh"] }
        var guestEnv = env
        if tty { guestEnv.insert("TERM=\(ProcessInfo.processInfo.environment["TERM"] ?? "xterm")", at: 0) }
        let req = ExecRequest(argv: argv, cwd: cwd, env: guestEnv, tty: tty)
        try UnixSocket.send(fd, try JSONEncoder().encode(req) + Data("\n".utf8), fds: [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO])

        // The server reads and writes this terminal directly; the client only
        // sets raw mode, relays window size and signals, and waits for the exit code.
        let term: Terminal? = tty ? try Terminal.current : nil
        if let term { try term.setraw() }
        defer { term?.tryReset() }
        var sources: [DispatchSourceSignal] = []
        for (sig, line) in tty ? [(SIGWINCH, "resize")] : [(SIGINT, ""), (SIGTERM, ""), (SIGHUP, "")] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            let msg = (line.isEmpty ? "signal \(sig)" : line) + "\n"
            s.setEventHandler { _ = writeAll(fd, Data(msg.utf8)) }
            s.resume()
            sources.append(s)
        }

        let reply = LineReader(fd).next().flatMap { try? JSONDecoder().decode(ExecReply.self, from: Data($0.utf8)) }
        sources.forEach { $0.cancel() }
        close(fd)
        term?.tryReset()
        guard let reply else { throw HakoError("sandbox \(name) closed the connection (it may have stopped)") }
        if let e = reply.error { throw HakoError(e) }
        if let code = reply.exit, code != 0 { throw ExitCode(code) }
    }

    static func socketPath(for name: String) throws -> String {
        let runs = Env.store.appending(path: "containers")
        let ids = ((try? FileManager.default.contentsOfDirectory(atPath: runs.path)) ?? []).filter { $0.hasPrefix(name) }
        let id: String
        if ids.contains(name) { id = name }
        else if ids.count == 1 { id = ids[0] }
        else if ids.isEmpty { throw HakoError("no running sandbox named \(name); see `hako ls`") }
        else { throw HakoError("\(name) matches several sandboxes: \(ids.sorted().joined(separator: ", "))") }
        let path = runs.appending(path: id).appending(path: "control.sock").path
        guard FileManager.default.fileExists(atPath: path) else {
            throw HakoError("sandbox \(id) has no control socket; it was started by an older hako or is still booting")
        }
        return path
    }
}
