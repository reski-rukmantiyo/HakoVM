import ArgumentParser
import Containerization
import ContainerizationOCI
import CryptoKit
import Foundation
import Logging

@main
struct Hako: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hako",
        abstract: "microVM runtime for AI workloads on macOS",
        subcommands: [Setup.self, Run.self, Exec.self, Ls.self, Bench.self, Pull.self, Commit.self, Mcp.self]
    )
}

struct CommonOptions: ParsableArguments {
    @Option(name: .long, help: "OCI image for the rootfs")
    var image: String = "ghcr.io/linuxcontainers/alpine:3.20"
    @Option(name: .long) var cpus: Int = 2
    @Option(name: .long, help: "Memory in MiB") var memory: UInt64 = 1024
    @Option(name: .long, help: "Rootfs size in MiB (default 2048). With --from, grows the commit's disk and filesystem; shrinking is refused") var fsSize: UInt64?
    @Option(name: .long, help: "Host dir to share, host:guest") var mount: [String] = []
    @Flag(name: .long) var verbose = false
    @Option(name: .long, help: "Extra kernel args, repeatable") var kernelArg: [String] = []
    @Flag(name: .long, help: "Give the guest a NAT network interface (off by default)") var network = false
    @Option(name: .long, help: "Boot from a committed rootfs instead of --image") var from: String?
    @Option(name: .long, help: "Kernel path (default ~/.hako/kernel/vmlinux-arm64)") var kernel: String?
    @Flag(name: .long, help: "Lean guest: no VM overhead cores/memory, minimal mounts, no masked paths") var lean = false
    @Flag(name: .long, help: "All Linux capabilities, no masked or read-only /proc paths (e.g. to run dockerd). The VM stays the isolation boundary") var privileged = false
    @Flag(name: .long, help: "Boot /sbin/init (systemd) as the guest's main process so systemctl works. Implies --privileged; the image must contain systemd") var systemd = false

    var allCapabilities: Bool { privileged || systemd }
}

extension CommonOptions {
    /// Resolve image + base rootfs, clone a private rootfs for this run, build the container.
    func makeContainer(_ mgr: inout ContainerManager, id: String) async throws -> (container: LinuxContainer, runfs: URL) {
        let store = mgr.imageStore
        let ref: String
        let base: URL
        let size: UInt64
        var growTools: Env.E2fsTools? = nil
        if let from {
            let meta = try Env.commitMeta(from)
            ref = meta.image; base = try Env.commitPath(from)
            size = fsSize?.mib() ?? meta.sizeInBytes
            guard size >= meta.sizeInBytes else {
                throw ValidationError("--fs-size \(size / 1_048_576) MiB is smaller than commit '\(from)' (\(meta.sizeInBytes / 1_048_576) MiB); shrinking is not supported")
            }
            if size > meta.sizeInBytes { growTools = try Env.requireE2fsTools() }
        } else {
            ref = Env.normalize(image); size = (fsSize ?? 2048).mib()
            let img = try await store.get(reference: ref, pull: true)
            base = try await Env.baseRootfs(for: img, sizeInBytes: size)
        }
        let img = try await store.get(reference: ref, pull: false)
        Env.reapStaleRuns()
        let dir = Env.store.appending(path: "containers").appending(path: id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "\(getpid())".write(to: dir.appending(path: "pid"), atomically: true, encoding: .utf8)
        try Env.writeMeta(.init(image: ref, sizeInBytes: size, created: Date(), cpus: cpus, memoryMiB: memory), to: dir.appending(path: "meta.json"))
        let runfs = dir.appending(path: "rootfs.ext4")
        try Env.clone(base, to: runfs)
        if let growTools { try Env.grow(runfs, to: size, with: growTools) }
        let rootfs = Containerization.Mount.block(format: "ext4", source: runfs.path, destination: "/", options: [])
        let c = try await mgr.create(id, image: img, rootfs: rootfs, networking: network) { cfg in try self.apply(to: &cfg) }
        return (c, runfs)
    }

    /// Applies the shared VM shape to a container configuration.
    func apply(to cfg: inout LinuxContainer.Configuration) throws {
        cfg.cpus = cpus
        cfg.memoryInBytes = memory.mib()
        cfg.process.arguments = systemd ? ["/sbin/init"] : ["/bin/sh", "-c", "exec sleep infinity"]
        if systemd {
            cfg.process.environmentVariables.append("container=hako")
            for dir in ["/run", "/run/lock", "/tmp"] {
                cfg.mounts.append(.any(type: "tmpfs", source: "tmpfs", destination: dir, options: ["nosuid", "nodev", "mode=1777"]))
            }
        }
        if network {
            // vmnet's gateway runs a DNS forwarder that follows the host's resolver;
            // public resolvers are only a fallback (some networks block them).
            let gw = cfg.interfaces.first?.ipv4Gateway.map { "\($0)" }
            cfg.dns = DNS(nameservers: (gw.map { [$0] } ?? []) + ["1.1.1.1", "8.8.8.8"])
        }
        if lean {
            cfg.cpuOverhead = 0
            cfg.memoryOverhead = 32.mib()
            cfg.mounts = [
                .any(type: "proc", source: "proc", destination: "/proc"),
                .any(type: "devtmpfs", source: "none", destination: "/dev", options: ["nosuid", "mode=755"]),
                .any(type: "devpts", source: "devpts", destination: "/dev/pts", options: ["nosuid", "noexec", "newinstance", "gid=5", "mode=0620", "ptmxmode=0666"]),
                .any(type: "tmpfs", source: "tmpfs", destination: "/dev/shm", options: ["nosuid", "noexec", "nodev", "mode=1777", "size=65536k"]),
            ]
            cfg.maskedPaths = []
            cfg.readonlyPaths = []
        }
        if allCapabilities {
            cfg.process.capabilities = .allCapabilities
            cfg.maskedPaths = []
            cfg.readonlyPaths = []
        }
        for m in mount {
            let p = m.split(separator: ":")
            guard p.count == 2 else { throw ValidationError("mount must be host:guest") }
            cfg.mounts.append(.share(source: String(p[0]), destination: String(p[1])))
        }
    }
}

/// One-time host setup: kernel, guest init, a base image.
struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Download the kernel, cache the base images, install e2fsprogs")
    @Flag(name: .long) var force = false

    func run() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Env.kernelPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        if force || !fm.fileExists(atPath: Env.kernelPath.path) {
            print("Downloading kernel (Linux 6.12, Apple Containerization config, 28 MB)...")
            let (dl, _) = try await URLSession.shared.download(from: URL(string: Env.kernelURL)!)
            let bytes = try Data(contentsOf: dl)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard digest == Env.kernelSHA256 else { throw HakoError("kernel checksum mismatch: got \(digest), expected \(Env.kernelSHA256)") }
            try? fm.removeItem(at: Env.kernelPath)
            try bytes.write(to: Env.kernelPath)
            print("Kernel installed at \(Env.kernelPath.path)")
        } else {
            print("Kernel present at \(Env.kernelPath.path)")
        }
        let store = try ImageStore(path: Env.store)
        for ref in [Env.initImage, "docker.io/library/alpine:3.20"] {
            let c = Clock()
            _ = try await store.get(reference: ref, pull: true)
            print("cached \(ref) (\(Int(c.ms)) ms)")
        }
        try installE2fsprogs()
        print("Ready. Try: hako run -- uname -a")
    }

    /// `--fs-size --from` and `commit resize` grow disks on the host with e2fsprogs.
    /// Without Homebrew this only warns: everything else works without it.
    func installE2fsprogs() throws {
        if let t = Env.e2fsTools() {
            print("e2fsprogs present at \(URL(fileURLWithPath: t.e2fsck).deletingLastPathComponent().path)")
            return
        }
        let path = ProcessInfo.processInfo.environment["PATH", default: ""].split(separator: ":").map(String.init)
        guard let brew = (path + ["/opt/homebrew/bin", "/usr/local/bin"]).map({ "\($0)/brew" })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            print("warning: Homebrew not found; skipping e2fsprogs. Growing disks (--fs-size with --from, commit resize) needs `brew install e2fsprogs`.")
            return
        }
        print("Installing e2fsprogs with Homebrew...")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: brew)
        p.arguments = ["install", "e2fsprogs"]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0, Env.e2fsTools() != nil else {
            throw HakoError("`brew install e2fsprogs` failed (exit \(p.terminationStatus))")
        }
        print("e2fsprogs installed")
    }
}

/// Pull an image into the local store so later boots are offline.
struct Pull: AsyncParsableCommand {
    @Argument var reference: String = "ghcr.io/linuxcontainers/alpine:3.20"
    func run() async throws {
        let store = try ImageStore(path: Env.store)
        let c = Clock()
        let ref = Env.normalize(reference)
        _ = try await store.get(reference: ref, pull: true)
        print("pulled \(ref) in \(Int(c.ms)) ms")
    }
}

/// Boot a fresh VM, exec one command, stream output, tear down.
struct Run: AsyncParsableCommand {
    @OptionGroup var opts: CommonOptions
    @Option(name: .long) var cwd: String = "/"
    @Option(name: .long, help: "After the command exits 0, save the rootfs as a named commit") var commit: String?
    @Option(name: .long, help: "Kill the command after N seconds (exit 124)") var timeout: Int?
    @Option(name: .long, help: "KEY=VALUE for the guest process, repeatable") var env: [String] = []
    @Flag(name: .long, help: "Capture output and print one JSON object instead of streaming") var json = false
    @Flag(name: [.customShort("t"), .long], help: "Attach this terminal to the command (interactive shell)") var tty = false
    @Argument(parsing: .captureForPassthrough) var command: [String] = ["/bin/sh", "-c", "uname -a"]

    func validate() throws {
        if tty && json { throw ValidationError("--tty and --json cannot be combined") }
        if tty && isatty(STDIN_FILENO) == 0 { throw ValidationError("--tty needs an interactive terminal on stdin") }
    }

    func run() async throws {
        // Watchdog: if teardown ever wedges past the deadline, exit anyway. The
        // VM lives in this process, so exiting destroys it.
        if let t = timeout {
            let grace = Double(t) + 30
            Task.detached {
                try? await Task.sleep(for: .seconds(grace))
                FileHandle.standardError.write("hako: watchdog fired after \(Int(grace))s; exiting\n".data(using: .utf8)!)
                Darwin.exit(124)
            }
        }
        let r = try await Sandbox.run(opts: opts, cwd: cwd, command: command, env: env, timeout: timeout, commit: commit, stream: !json, tty: tty)
        if json {
            let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
            print(String(decoding: try enc.encode(r), as: UTF8.self))
        } else if let c = r.committed {
            FileHandle.standardError.write("committed \(c)\n".data(using: .utf8)!)
        }
        if r.exit != 0 { throw ExitCode(r.exit) }
    }
}

/// List running sandboxes and saved commits.
struct Ls: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List running sandboxes and saved commits")

    func run() async throws {
        let fm = FileManager.default
        var rows: [[String]] = [["NAME", "STATUS", "IMAGE", "CPUS", "MEMORY", "DISK", "CREATED", "UPDATED"]]
        func row(_ name: String, _ status: String, _ m: Env.Meta, disk: URL) {
            let updated = (try? fm.attributesOfItem(atPath: disk.path))?[.modificationDate] as? Date
            rows.append([name, status, m.image, m.cpus.map(String.init) ?? "-", m.memoryMiB.map(Self.size) ?? "-",
                         Self.size(m.sizeInBytes / 1_048_576), Self.date(m.created), updated.map(Self.date) ?? "-"])
        }

        let runs = Env.store.appending(path: "containers")
        for id in ((try? fm.contentsOfDirectory(atPath: runs.path)) ?? []).sorted() {
            let d = runs.appending(path: id)
            guard let txt = try? String(contentsOf: d.appending(path: "pid"), encoding: .utf8),
                  let pid = pid_t(txt.trimmingCharacters(in: .whitespacesAndNewlines)), kill(pid, 0) == 0 || errno == EPERM,
                  let m = Env.readMeta(d.appending(path: "meta.json")) else { continue }
            row(id, "running", m, disk: d.appending(path: "rootfs.ext4"))
        }
        for f in ((try? fm.contentsOfDirectory(atPath: Env.commitsDir.path)) ?? []).filter({ $0.hasSuffix(".json") }).sorted() {
            let name = String(f.dropLast(5))
            guard let m = try? Env.commitMeta(name) else { continue }
            row(name, "committed", m, disk: try Env.commitPath(name))
        }

        let widths = rows[0].indices.map { i in rows.map { $0[i].count }.max() ?? 0 }
        for r in rows {
            print(zip(r, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }.joined(separator: "  ")
                .trimmingCharacters(in: .whitespaces))
        }
    }

    static func size(_ mib: UInt64) -> String {
        mib >= 1024 && mib % 1024 == 0 ? "\(mib / 1024) GiB" : mib >= 1024 ? String(format: "%.1f GiB", Double(mib) / 1024) : "\(mib) MiB"
    }
    static func date(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }
}

/// Remove committed rootfs images. `hako ls` lists them.
struct Commit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Manage committed rootfs images (list them with `hako ls`)", subcommands: [Remove.self, Resize.self])
    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rm")
        @Argument var name: String
        func run() async throws {
            try? FileManager.default.removeItem(at: try Env.commitPath(name))
            try? FileManager.default.removeItem(at: Env.commitsDir.appending(path: "\(name).json"))
        }
    }

    /// The guest can't grow its root online: the framework formats ext4 with
    /// sparse_super2, which the kernel's online resize rejects. So grow offline here.
    struct Resize: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Grow a commit's disk (needs e2fsprogs; `hako setup` installs it)",
            discussion: "Do not run while a session that will --commit to the same name is open: its exit overwrites the result.")
        @Argument var name: String
        @Option(name: .long, help: "New disk size in MiB") var size: UInt64

        func run() async throws {
            let meta = try Env.commitMeta(name)
            let path = try Env.commitPath(name)
            let newBytes = size.mib()
            let current = try FileManager.default.attributesOfItem(atPath: path.path)[.size] as? UInt64 ?? meta.sizeInBytes
            guard newBytes > current else {
                throw HakoError("\(name) is already \(current / 1_048_576) MiB; resize only grows")
            }
            let tools = try Env.requireE2fsTools()

            let tmp = Env.commitsDir.appending(path: ".resize-\(UUID().uuidString).ext4")
            defer { try? FileManager.default.removeItem(at: tmp) }
            try Env.clone(path, to: tmp)
            try Env.grow(tmp, to: newBytes, with: tools)
            guard rename(tmp.path, path.path) == 0 else { throw HakoError("replace \(path.path): \(String(cString: strerror(errno)))") }
            var updated = meta
            updated.sizeInBytes = newBytes
            try Env.writeMeta(updated, to: Env.commitsDir.appending(path: "\(name).json"))
            print("\(name): \(current / 1_048_576) MiB -> \(size) MiB")
        }
    }
}

/// Measure boot, exec latency, and teardown. This is the number that decides
/// whether a warm pool is needed and how big.
struct Bench: AsyncParsableCommand {
    @OptionGroup var opts: CommonOptions
    @Option(name: .long, help: "Number of execs to time inside the booted VM") var execs: Int = 20

    func run() async throws {
        let log = Env.makeLogger(verbose: opts.verbose)
        let total = Clock()
        var mgr = try await Env.manager(logger: log, extraKernelArgs: opts.kernelArg, network: opts.network, kernelOverride: opts.kernel)
        let id = "bench-\(UUID().uuidString.prefix(8).lowercased())"

        let tCreate = Clock()
        let (container, _) = try await opts.makeContainer(&mgr, id: id)
        defer { try? mgr.delete(id) }
        let msRootfs = tCreate.ms

        let tBoot = Clock()
        try await container.create()
        try await container.start()
        let msBoot = tBoot.ms

        var lat: [Double] = []
        for i in 0..<execs {
            let t = Clock()
            let out = BufferWriter()
            let p = try await container.exec("e\(i)") { c in
                c.arguments = ["/bin/true"]
                c.stdout = out
            }
            try await p.start()
            _ = try await p.wait()
            try await p.delete()
            lat.append(t.ms)
        }

        let tStop = Clock()
        try await container.stop()
        let msStop = tStop.ms

        lat.sort()
        func pct(_ q: Double) -> Int { Int(lat[min(lat.count - 1, Int(Double(lat.count) * q))]) }
        print("rootfs prepare : \(Int(msRootfs)) ms")
        print("boot to init   : \(Int(msBoot)) ms")
        print("exec p50/p90/max: \(pct(0.5)) / \(pct(0.9)) / \(Int(lat.last ?? 0)) ms  (n=\(execs))")
        print("stop           : \(Int(msStop)) ms")
        print("total          : \(Int(total.ms)) ms")
    }
}
