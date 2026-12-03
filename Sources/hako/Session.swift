import Containerization
import ContainerizationError
import ContainerizationOCI
import ContainerizationOS
import Darwin
import Foundation
import HakoCore
import Logging

/// Everything that defines one sandbox VM.
struct SandboxSpec: Sendable, Codable {
    var image: String = Env.defaultImage
    var from: String? = nil
    var cpus: Int = 2
    var memoryMiB: UInt64 = 1024
    /// nil: 2048 MiB for an image, the commit's own size with `from`. With `from`, a
    /// larger value grows the clone on the host before boot.
    var fsSizeMiB: UInt64? = nil
    var mounts: [MountSpec] = []
    var network = false
    var lean = false
    /// All capabilities, no masked or read-only /proc paths. The VM stays the boundary.
    var privileged = false
    /// Boot /sbin/init as the guest's main process. Implies `privileged`.
    var systemd = false
    var kernelArgs: [String] = []
    var kernel: String? = nil
    var verbose = false
    /// Put git config, git hooks and tool settings in writable shares back after the run.
    var protect = true
    var extraProtected: [String] = []
    /// Fetch the image from its registry when it is not in the local store.
    var allowPull = true

    static let defaultFsSizeMiB: UInt64 = 2048
    var allCapabilities: Bool { privileged || systemd }

    static let cpuRange = 1...max(1, ProcessInfo.processInfo.activeProcessorCount)
    static let memoryRange: ClosedRange<UInt64> = 64...UInt64(max(64, ProcessInfo.processInfo.physicalMemory / 1_048_576))
    static let fsSizeRange: ClosedRange<UInt64> = 64...1_048_576

    func validate() throws {
        guard Self.cpuRange.contains(cpus) else { throw HakoError("--cpus must be between 1 and \(Self.cpuRange.upperBound)") }
        guard Self.memoryRange.contains(memoryMiB) else { throw HakoError("--memory must be between 64 and \(Self.memoryRange.upperBound) MiB") }
        if let fsSizeMiB, !Self.fsSizeRange.contains(fsSizeMiB) {
            throw HakoError("--fs-size must be between 64 and \(Self.fsSizeRange.upperBound) MiB")
        }
        if lean && systemd { throw HakoError("--lean and --systemd cannot be combined: systemd needs the mounts --lean drops") }
        for m in mounts { try m.validateOnDisk() }
        if let from { try CommitName.validate(from) }
    }
}

struct ExecRequest: Sendable {
    var argv: [String]
    var cwd = "/"
    var env: [String] = []
    /// Seconds. nil waits for as long as the command runs.
    var timeout: Int? = nil
}

/// A pseudo-terminal for one command. The command's output arrives on stdout
/// only; `resizes` and `signals` are passed on to it while it runs.
struct TtyIO: Sendable {
    var size: Terminal.Size
    var resizes: AsyncStream<Terminal.Size>
    var signals: AsyncStream<Int32>
}

struct ExecOutcome: Sendable {
    var exit: Int32
    var timedOut = false
    var cancelled = false
    var ms: Int
}

struct StopReport: Sendable {
    var quarantinedSymlinks: [String] = []
    var restoredPaths: [String] = []
    /// Directory holding what was found in place of the restored paths.
    var kept: String? = nil
    var committed: String? = nil
}

/// One running microVM. Boot it once, run any number of commands in it, stop it.
/// Stopping always destroys the VM and its private disk; `commit` keeps a copy.
actor Session {
    nonisolated let id: String
    nonisolated let spec: SandboxSpec
    nonisolated let bootMs: Int
    nonisolated let imageRef: String
    nonisolated let sizeInBytes: UInt64
    nonisolated let started = Date()

    private var mgr: ContainerManager
    private let container: LinuxContainer
    private let runfs: URL
    private let vm: (any VirtualMachineInstance)?
    private let guards: [ShareGuard.Snapshot]
    private var seq = 0
    private var stopped = false
    /// Set when the VM had to be stopped at the hypervisor because the guest stopped answering.
    private(set) var dead = false
    private(set) var lastUsed = ContinuousClock.now
    private(set) var running = 0

    private init(id: String, spec: SandboxSpec, bootMs: Int, imageRef: String, sizeInBytes: UInt64, mgr: ContainerManager,
                 container: LinuxContainer, runfs: URL, vm: (any VirtualMachineInstance)?, guards: [ShareGuard.Snapshot]) {
        self.id = id; self.spec = spec; self.bootMs = bootMs; self.imageRef = imageRef; self.sizeInBytes = sizeInBytes
        self.mgr = mgr; self.container = container; self.runfs = runfs; self.vm = vm; self.guards = guards
    }

    /// Boots a VM for `spec` and returns once its guest agent accepts commands.
    static func start(_ spec: SandboxSpec, idPrefix: String = "hako") async throws -> Session {
        try spec.validate()
        let log = Env.makeLogger(verbose: spec.verbose)
        trace("manager init")
        var mgr = try await Env.manager(logger: log, extraKernelArgs: spec.kernelArgs, network: spec.network, kernelOverride: spec.kernel)
        let id = "\(idPrefix)-\(UUID().uuidString.prefix(8).lowercased())"
        let fm = FileManager.default

        // Record protected paths before the guest can touch the shares.
        var guards: [ShareGuard.Snapshot] = []
        if spec.protect {
            for m in spec.mounts where !m.readOnly {
                guards.append(try ShareGuard.snapshot(root: m.host, extra: spec.extraProtected))
            }
        }

        trace("resolve image")
        let ref: String, size: UInt64
        let img: Containerization.Image
        Env.reapStaleRuns()
        let dir = Env.containersDir.appending(path: id)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var keepDir = false
        defer { if !keepDir { try? fm.removeItem(at: dir) } }
        try "\(getpid())".write(to: dir.appending(path: "pid"), atomically: true, encoding: .utf8)
        let runfs = dir.appending(path: "rootfs.ext4")

        if let from = spec.from {
            let meta = try Env.commitMeta(from)
            ref = meta.image; size = spec.fsSizeMiB.map { $0 * 1_048_576 } ?? meta.sizeInBytes
            guard size >= meta.sizeInBytes else {
                throw HakoError("--fs-size \(size / 1_048_576) MiB is smaller than commit \(from) (\(meta.sizeInBytes / 1_048_576) MiB); shrinking is not supported")
            }
            let tools = size > meta.sizeInBytes ? try Env.requireE2fsTools() : nil
            img = try await Env.image(ref, pull: false, store: mgr.imageStore)
            try Env.clone(try Env.commitPath(from), to: runfs)
            if let tools { try Env.grow(runfs, to: size, with: tools) }
        } else {
            ref = ImageRef.normalize(spec.image); size = (spec.fsSizeMiB ?? SandboxSpec.defaultFsSizeMiB) * 1_048_576
            img = try await Env.image(ref, pull: spec.allowPull, store: mgr.imageStore)
            let snaps = try Env.snapshots(sizeInBytes: size)
            try await snaps.unpack(img)
            _ = try await snaps.clone(img, to: runfs)
        }
        trace("rootfs cloned")

        let rootfs = Containerization.Mount.block(format: "ext4", source: runfs.path, destination: "/", options: [])
        // The VM gets the requested memory plus room for the guest kernel and agent.
        let overhead: UInt64 = spec.lean ? 32 : 128
        let vmRes = VMResources(cpus: spec.cpus, memoryInBytes: (spec.memoryMiB + overhead) * 1_048_576)
        let container = try await mgr.create(id, image: img, rootfs: rootfs, networking: spec.network, vm: vmRes) { cfg in
            cfg.cpus = spec.cpus
            cfg.memoryInBytes = spec.memoryMiB * 1_048_576
            cfg.process.arguments = spec.systemd ? ["/sbin/init"] : ["/bin/sh", "-c", "exec sleep infinity"]
            if spec.systemd {
                cfg.process.environmentVariables.append("container=hako")
                for dir in ["/run", "/run/lock", "/tmp"] {
                    cfg.mounts.append(.any(type: "tmpfs", source: "tmpfs", destination: dir, options: ["nosuid", "nodev", "mode=1777"]))
                }
            }
            if spec.lean {
                cfg.mounts = [
                    .any(type: "proc", source: "proc", destination: "/proc"),
                    .any(type: "devtmpfs", source: "none", destination: "/dev", options: ["nosuid", "mode=755"]),
                    .any(type: "devpts", source: "devpts", destination: "/dev/pts", options: ["nosuid", "noexec", "newinstance", "gid=5", "mode=0620", "ptmxmode=0666"]),
                    .any(type: "tmpfs", source: "tmpfs", destination: "/dev/shm", options: ["nosuid", "noexec", "nodev", "mode=1777", "size=65536k"]),
                ]
                cfg.maskedPaths = []
                cfg.readonlyPaths = []
            }
            if spec.allCapabilities {
                cfg.process.capabilities = .allCapabilities
                cfg.maskedPaths = []
                cfg.readonlyPaths = []
            }
            for m in spec.mounts {
                // "ro" is enforced by Virtualization.framework on the host side of the share.
                cfg.mounts.append(.share(source: m.host, destination: m.guest, options: m.readOnly ? ["ro"] : []))
            }
        }

        let tBoot = Clock()
        do {
            trace("create")
            try await container.create()
            trace("start")
            try await container.start()
        } catch {
            try? await container.stop()
            try? mgr.delete(id)
            throw error
        }
        trace("booted")
        // Hypervisor-level handle for a hard stop when the guest agent is unresponsive.
        let vm = try? await container.withVirtualMachineInstance { $0 }
        keepDir = true
        let session = Session(id: id, spec: spec, bootMs: Int(tBoot.ms), imageRef: ref, sizeInBytes: size, mgr: mgr,
                              container: container, runfs: runfs, vm: vm, guards: guards)
        if spec.systemd {
            do { try await session.waitForSystemd() } catch { _ = try? await session.stop(hurry: true); throw error }
        }
        return session
    }

    /// Waits up to 30 s for systemd to settle, so the first command sees running services.
    private func waitForSystemd() async throws {
        trace("waiting for systemd")
        let script = "command -v systemctl >/dev/null || exit 127; until [ -S /run/systemd/private ]; do sleep 0.05; done; systemctl is-system-running --wait >/dev/null 2>&1; exit 0"
        let o = try await exec(ExecRequest(argv: ["/bin/sh", "-c", script], timeout: 30), stdout: DiscardWriter(), stderr: DiscardWriter())
        if o.exit == 127 { throw HakoError("--systemd: the image has no systemctl; install systemd and systemd-sysv first") }
        if dead { throw HakoError("--systemd: the guest stopped answering while systemd started") }
        if o.timedOut { warn("warning: systemd did not finish starting within 30 s; continuing") }
        trace("systemd ready exit=\(o.exit)")
    }

    /// How long the sandbox has had no command running, or nil while one runs.
    func idleTime() -> Duration? { running > 0 ? nil : ContinuousClock.now - lastUsed }

    private func hardStop() async {
        trace("hard stop: vm.stop()")
        // Set before the await: readers take `dead` to mean the hypervisor stop has begun.
        dead = true
        let vm = self.vm
        let r: Bounded<Void> = await shielded(5) { try await vm?.stop() }
        trace("hard stop done: \(r.finished)")
    }

    /// Runs one command in the VM. Output goes to the given writers as it arrives.
    /// A command that outlives its timeout is killed and reported with exit 124;
    /// if the guest no longer answers, the whole VM is stopped.
    func exec(_ req: ExecRequest, stdout: any Writer, stderr: any Writer, stdin: (any ReaderStream)? = nil, tty: TtyIO? = nil) async throws -> ExecOutcome {
        guard !stopped, !dead else { throw HakoError("sandbox \(id) is no longer running") }
        guard !req.argv.isEmpty else { throw HakoError("no command given") }
        seq += 1; running += 1
        lastUsed = .now
        defer { running -= 1; lastUsed = .now }
        let t = Clock()
        let allCaps = spec.allCapabilities, isTty = tty != nil
        let proc = try await container.exec("x\(seq)") { p in
            p.arguments = req.argv
            p.workingDirectory = req.cwd
            p.environmentVariables += req.env
            if allCaps { p.capabilities = .allCapabilities }
            p.stdin = stdin
            p.stdout = stdout
            if isTty { p.terminal = true } else { p.stderr = stderr }
        }
        try await proc.start()
        // The wait below can outlive a hard stop: the agent RPC does not always
        // fail once the VM is gone. The killer settles it instead (nil = hard-stopped).
        let settle = Once<Bounded<ExitStatus?>?>()
        var ttyTasks: [Task<Void, Never>] = []
        if let tty {
            try? await proc.resize(to: tty.size)
            ttyTasks = [
                Task { for await s in tty.resizes { try? await proc.resize(to: s) } },
                Task {
                    // A command that ignores hangup or termination must not keep the VM alive
                    // after its terminal is gone: SIGKILL it after a grace period.
                    var killer: Task<Void, Never>? = nil
                    for await sig in tty.signals {
                        try? await proc.kill(Signal(rawValue: sig))
                        if (sig == SIGHUP || sig == SIGTERM) && killer == nil {
                            killer = Task {
                                guard (try? await Task.sleep(for: .seconds(5))) != nil else { return }
                                trace("grace expired; SIGKILL")
                                // A starved guest never answers the kill; then stop the VM itself.
                                let killed: Bounded<Void> = await shielded(3) { try await proc.kill(.kill) }
                                if !killed.finished {
                                    await self.hardStop()
                                    settle.resolve(nil)
                                }
                            }
                        }
                    }
                    killer?.cancel()
                },
            ]
        }
        defer { ttyTasks.forEach { $0.cancel() } }
        // The agent-side timeout is unreliable when the guest is starved (fork
        // bomb), so enforce the deadline on the host as well.
        let timeout = req.timeout
        let hostDeadline = timeout.map { Double($0) + 1.0 } ?? 1e9
        trace("waiting (timeout \(timeout.map(String.init) ?? "none"))")
        let waitTask = Task { () -> Bounded<ExitStatus?> in
            await withDeadline(hostDeadline) { () -> ExitStatus? in
                do {
                    return try await proc.wait(timeoutInSeconds: timeout.map { Int64($0) })
                } catch let e as ContainerizationError where e.code == .timeout {
                    return nil                                    // the guest agent's own timeout fired
                }
            }
        }
        Task { settle.resolve(await waitTask.value) }
        let settled = await withTaskCancellationHandler { await settle.value } onCancel: { waitTask.cancel() }
        var out = ExecOutcome(exit: 0, ms: 0)
        guard let waited = settled else {
            // Stopped at the hypervisor after a hangup the command ignored.
            out.exit = 137
            out.ms = Int(t.ms)
            return out
        }
        switch waited {
        case .done(let st?):
            out.exit = st.exitCode
        case .failed(let why):
            _ = await shielded(3) { try await proc.delete() }
            throw HakoError("the guest agent failed while running the command: \(why)")
        case .done(nil), .expired:
            out.cancelled = Task.isCancelled
            out.timedOut = !out.cancelled
            out.exit = out.cancelled ? 130 : 124
            // Best effort inside the guest, bounded; a fork bomb can starve the agent.
            let killed: Bounded<Void> = await shielded(3) { try await proc.kill(.kill); _ = try await proc.wait(timeoutInSeconds: 2) }
            if !killed.finished { await hardStop() }
        }
        trace("wait done timedOut=\(out.timedOut) exit=\(out.exit)")
        if !dead { _ = await shielded(3) { try await proc.delete() } }
        out.ms = Int(t.ms)
        return out
    }

    /// Saves the disk of the running VM as a commit. The guest filesystem is
    /// frozen for the instant of the copy, so the image is consistent.
    func snapshot(name: String, overwrite: Bool) async throws {
        guard !stopped, !dead else { throw HakoError("sandbox \(id) is no longer running") }
        try CommitName.validate(name)
        if !overwrite && Env.commitExists(name) { throw HakoError("a commit named \(name) already exists; pick another name") }
        let container = self.container
        let frozen: Bounded<Void> = await withDeadline(10) { try await container.filesystemOperation(operation: .freeze, path: "/") }
        guard case .done = frozen else { throw HakoError("could not freeze the guest filesystem for a snapshot") }
        var saveError: Error? = nil
        do { try Env.saveCommit(name, rootfs: runfs, image: imageRef, sizeInBytes: sizeInBytes, overwrite: overwrite) } catch { saveError = error }
        let thawed: Bounded<Void> = await shielded(10) { try await container.filesystemOperation(operation: .thaw, path: "/") }
        if !thawed.finished { await hardStop() }
        if let saveError { throw saveError }
    }

    /// Stops the VM, cleans the shares, and deletes the private disk. With
    /// `commit`, the disk is saved under that name first.
    @discardableResult
    func stop(commit: String? = nil, overwrite: Bool = true, hurry: Bool = false) async throws -> StopReport {
        guard !stopped else { return StopReport() }
        stopped = true
        var report = StopReport()
        if !dead {
            trace("stopping container")
            let container = self.container
            let r: Bounded<Void> = await shielded(hurry ? 3 : 10) { try await container.stop() }
            trace("container.stop finished=\(r.finished)")
            if !r.finished { await hardStop() }
        }
        // The VM is gone; nothing in the guest can race the host from here on.
        for m in spec.mounts where !m.readOnly {
            report.quarantinedSymlinks += SymlinkQuarantine.sweep(shareRoot: m.host)
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        for (i, g) in guards.enumerated() {
            let keep = Env.quarantineDir.appending(path: "\(stamp)-\(id)").appending(path: "share\(i)").path
            let lines = ShareGuard.restore(g, keepIn: keep)
            guard !lines.isEmpty else { continue }
            report.restoredPaths += lines.map { "\(g.root)/\($0)" }
            report.kept = Env.quarantineDir.appending(path: "\(stamp)-\(id)").path
            try? "\(g.root)\n".write(toFile: keep + "/SHARE", atomically: true, encoding: .utf8)
        }

        var failure: Error? = nil
        if let name = commit {
            do {
                try Env.saveCommit(name, rootfs: runfs, image: imageRef, sizeInBytes: sizeInBytes, overwrite: overwrite)
                report.committed = name
            } catch { failure = error }
        }
        try? mgr.delete(id)
        try? FileManager.default.removeItem(at: Env.containersDir.appending(path: id))
        trace("stopped")
        if let failure { throw failure }
        return report
    }
}
