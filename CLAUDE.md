# HakoVM

Firecracker-style microVM runtime for macOS, built on Apple's Containerization
framework. Purpose: disposable, hardware-isolated sandboxes for AI agent
workloads. Swift 6, Apple Silicon, macOS 26+.

## Architecture

```
Sources/hako/
  Hako.swift    # ArgumentParser CLI: Setup, Pull, Run, Exec, Ls, Bench, Commit, Mcp; CommonOptions.makeContainer
  Sandbox.swift # Sandbox.run: boot → exec → bounded teardown → RunResult; withDeadline; HAKO_TRACE
  Mcp.swift     # MCP stdio server (hand-rolled JSON-RPC, no SDK): hako_run, hako_commits
  Exec.swift    # `hako exec`: per-run control.sock (unix socket, fds passed via SCM_RIGHTS); ControlServer + client
  Env.swift    # Env (paths, ContainerManager factory), BufferWriter,
               # HandleWriter (Writer impls), Clock
signing/vz.entitlements   # com.apple.security.virtualization
~/.hako/                  # data dir: kernel/, store/, rootfs/, commits/
docs/                     # architecture, design, performance, comparison, roadmap
hooks/claude-code-bash.py # PreToolUse hook: Bash → hako run
scripts/isobench.sh       # cross-runtime benchmark (docker/container/lima)
install.sh                # curl | sh installer, pulls latest GitHub release
```

Stack: hako → Containerization (ContainerManager, LinuxContainer, exec over
vsock gRPC) → Virtualization.framework. Guest init is Apple's prebuilt
`ghcr.io/apple/containerization/vminit:<framework version>`; no Linux build.

## Key facts

- Framework pinned `exact: "0.44.0"` in Package.swift. Bump deliberately;
  the vminit image reference in Env.swift must match the framework version.
- Binary must be codesigned with the virtualization entitlement or VM creation
  fails. `make build` does it. After a bare `swift build`, run `make sign`.
- Networking is off by default. `--network` builds a `VmnetNetwork` (macOS 26
  API; Package.swift declares `.macOS("26.0")`) and sets DNS. Works with the
  ad-hoc signature, no vmnet entitlement needed.
- Short image names are normalized Docker-style in `Env.normalize`
  (`python:3.12-alpine` → `docker.io/library/python:3.12-alpine`). The
  framework rejects unqualified refs.
- `hako setup` downloads `vmlinux-arm64` from this repo's `kernel-6.12`
  GitHub release (built from apple/containerization `kernel/` with
  `make TARGET_ARCH=arm64`, needs the `container` CLI) and verifies SHA256
  in `Env.kernelSHA256`. Rebuilding the kernel means a new release asset and
  a new hash.
- Rootfs: `Env.baseRootfs` flattens an image to `~/.hako/rootfs/<digest>-<MiB>.ext4`
  once; each run `clonefile`s it into `~/.hako/store/containers/<id>/rootfs.ext4`
  and passes it as `Mount.block` to `mgr.create(id, image:, rootfs:)`.
  `--commit` clones the run's file to `~/.hako/commits/NAME.ext4` + `NAME.json`.
- `--fs-size` with `--from` grows the cloned disk on the host before boot
  (`Env.grow`: truncate, `e2fsck -fy`, `resize2fs`, from Homebrew e2fsprogs).
  `hako setup` runs `brew install e2fsprogs` when missing (warns, no fail, without brew);
  `Env.e2fsTools` is the one lookup (PATH, then the keg sbin). It refuses to shrink. The guest cannot do it: the framework's ext4 formatter
  sets `sparse_super2`, and the kernel will not resize that online.
- `--lean` sets cpuOverhead 0, memoryOverhead 32 MiB, four mounts, no masked
  or readonly paths. ~30 ms faster. Opt-in.
- `hooks/claude-code-bash.py` is a PreToolUse hook returning `updatedInput`;
  test it by piping a JSON tool call into it and running the printed command.
- `run` strips a leading `--` from the passthrough args; ArgumentParser leaves
  it in.
- zsh is the shell here. Word-splitting loops need `bash` or an array.

- Teardown is deadline-bounded (`withDeadline` in Sandbox.swift). A fork bomb
  starves vminitd so the agent-side `wait(timeoutInSeconds:)` never returns;
  the host-side deadline plus `vm.stop()` (hypervisor level) handles it. The
  CLI also arms a watchdog at timeout+30 s. `HAKO_TRACE=1` prints phase timings
  to stderr; use it first for any hang.
- `CommonOptions` can't be constructed with `init()`; use
  `try CommonOptions.parse([])` (see Mcp.swift).
- Every `Sandbox.run` serves `~/.hako/store/containers/<id>/control.sock` (mode 0600,
  peer uid checked) once booted. `hako exec` sends its stdin/stdout/stderr fds plus one
  JSON request line; the server execs with those fds directly, so there is no byte relay.
  The server ignores SIGPIPE: a dead client must never kill the process that holds the VM.
- `hako exec` signals go to the exec's process group through the agent's raw
  `kill(pid: -leader)` RPC (vmexec `setsid`s each exec, so `LinuxProcess.pid`
  is the pgid). Do not use a helper exec for this: an orphan writer flooding
  stdout spins vminitd's relay loop, and no new guest process can start until
  it stops. Do not stall the stdout writer either; vminitd's vsock write blocks
  and the whole VM wedges.
- Red-team script: `scripts/redteam.sh`; findings and fixes in docs/security.md.

## Build & test

```bash
make build
.build/release/hako bench --execs 20         # boot ~300ms, exec ~10ms expected
.build/release/hako run --mount /tmp/x:/work -- /bin/sh -c 'ls /work'
```

There are no unit tests yet. `bench` is the regression check; record numbers
in PRs touching boot or exec.

## Reference source

Apple's framework source, including the `cctl` example client this was
modelled on, is at https://github.com/apple/containerization. Read
`Sources/cctl/RunCommand.swift` and `Sources/Containerization/ContainerManager.swift`
before touching the boot path.
