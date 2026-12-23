# CLI reference

Every `hako` command and option. `hako help <command>` prints the same
information for one command. For worked examples, read
[examples.md](examples.md). For JSON output used by agents, read
[agents.md](agents.md).

| Command | What it does |
|---|---|
| [`setup`](#hako-setup) | Download the kernel, cache the base images, install e2fsprogs |
| [`run`](#hako-run) | Boot a fresh VM, run one command in it, destroy it |
| [`up`](#hako-up) | Boot a sandbox that stays up |
| [`exec`](#hako-exec) | Run a command in a sandbox started with `hako up` |
| [`down`](#hako-down) | Destroy a sandbox started with `hako up` |
| [`ps`](#hako-ps) | List sandboxes started with `hako up` |
| [`ls`](#hako-ls) | List running sandboxes and saved commits |
| [`pull`](#hako-pull) | Fetch an image into the local store |
| [`commit`](#hako-commit) | List, save, remove or grow committed disks |
| [`network`](#hako-network) | Create, list or remove named NAT and internal networks |
| [`mcp`](#hako-mcp) | Serve hako as an MCP tool server on stdio |
| [`bench`](#hako-bench) | Measure boot, exec and stop times |
| [`gc`](#hako-gc) | Remove leftovers from crashed runs and rebuildable caches |
| [`info`](#hako-info) | Show versions, paths and what is cached |

## Exit codes

| Code | Meaning |
|---|---|
| the command's own code | The guest command ran and exited |
| `124` | The command was killed at `--timeout` |
| `125` | hako could not run the command (bad option, boot failure, missing sandbox) |

With `--json`, hako prints exactly one JSON object on every path, errors
included.

## Environment variables

| Variable | Effect |
|---|---|
| `HAKO_HOME` | Data directory. Default `~/.hako`. Use a scratch directory for tests |
| `HAKO_TRACE=1` | Print phase timings to stderr. Use it first for any hang |

The Claude Code hook reads its own `HAKO_*` variables. They are listed in
[agents.md](agents.md).

## VM options

`run`, `up` and `bench` take these options.

| Option | Default | Effect |
|---|---|---|
| `--image REF` | `docker.io/library/alpine:3.20` | OCI image for the rootfs. Short names resolve like Docker |
| `--from NAME` | | Boot a clone of a commit instead of `--image` |
| `--cpus N` | `2` | Virtual CPUs |
| `--memory MIB` | `1024` | Memory in MiB |
| `--fs-size MIB` | `2048` | Rootfs size. The guest cannot use more host disk than this. With `--from`, grows the commit's disk; shrinking is refused |
| `--mount HOST:GUEST[:ro]` | | Share a host directory. `:ro` is enforced by the host. Repeatable |
| `--net MODE` | `nat:default` | Guest network: `none`, `nat`, `nat:NAME`, `host-only`, `internal:NAME`, `egress:PROFILE`, `bridged:IFACE`. See [networking.md](networking.md) |
| `--ip CIDR` | | With `bridged`: a static address such as `192.168.1.50/24` instead of DHCP. Needs `--gateway` |
| `--gateway ADDR` | | With `--ip`: the LAN's router, also used as the DNS server |
| `--network` | | Same as `--net nat:default`. Kept for older scripts; cannot be combined with `--net` |
| `--lean` | | Minimal guest mounts and less VM memory overhead. Cannot be combined with `--systemd` |
| `--privileged` | | All Linux capabilities and no masked or read-only `/proc` paths, e.g. to run dockerd. The VM is still the boundary |
| `--systemd` | | Boot `/sbin/init` so `systemctl` works. Implies `--privileged`; the image must contain systemd |
| `--protect PATH` | | Also restore this path, relative to each writable share, after the run. Repeatable |
| `--no-protect` | | Do not restore git config, git hooks and tool settings in writable shares |
| `--kernel PATH` | `~/.hako/kernel/vmlinux-arm64` | Kernel to boot |
| `--kernel-arg ARG` | | Extra kernel argument. Repeatable |
| `--verbose` | | More boot output |

## hako setup

```
hako setup [--force]
```

Downloads the kernel, checks its SHA-256, caches Apple's guest init and
alpine, and installs e2fsprogs with Homebrew when run from a terminal. Run it
once after installing.

| Option | Effect |
|---|---|
| `--force` | Download the kernel again even if it is present |

## hako run

```
hako run [VM options] [options] [-- COMMAND ...]
```

Boots a fresh VM, runs one command, and destroys the VM. The default command
is `/bin/sh -c "uname -a"`.

| Option | Default | Effect |
|---|---|---|
| `--cwd DIR` | `/` | Working directory in the guest |
| `--env KEY=VALUE` | | Environment variable for the guest process. Repeatable |
| `--timeout S` | | Kill the command after S seconds and exit `124` |
| `--commit NAME` | | Save the rootfs as a commit after the command exits 0 |
| `--json` | | Capture output and print one JSON object instead of streaming |
| `--max-output BYTES` | `8388608` | With `--json`, bytes of stdout, and of stderr, to keep |
| `-i`, `--stdin` | | Forward hako's standard input to the command |
| `-t`, `--tty` | | Attach this terminal for an interactive shell. Any exit that is not a timeout commits |
| `--raw` | | Print guest output to a terminal unfiltered, control sequences included |

Under `-t`, cursor control passes through. Clipboard, title and terminal
queries are dropped unless you pass `--raw`.

## hako up

```
hako up [VM options] [options] [NAME]
```

Boots a sandbox that stays up. Files and processes persist between `hako exec`
calls. A name is generated when you omit it. Names use letters, digits, `.`,
`-` and `_`.

| Option | Default | Effect |
|---|---|---|
| `--idle-timeout S` | `1800` | Destroy the sandbox after S idle seconds. `0` keeps it until `hako down` |
| `--ensure` | | Succeed silently if a sandbox with this name is already running |

## hako exec

```
hako exec NAME [options] -- COMMAND [ARGS ...]
```

Runs a command in a sandbox started with `hako up`. Each exec has its own PID
namespace, so `ps` in one exec does not show processes of another.

| Option | Default | Effect |
|---|---|---|
| `--cwd DIR` | `/` | Working directory in the guest |
| `--env KEY=VALUE` | | Environment variable for the guest process. Repeatable |
| `--timeout S` | | Kill the command after S seconds and exit `124` |
| `--json` | | Capture output and print one JSON object instead of streaming |
| `--max-output BYTES` | `8388608` | With `--json`, bytes of stdout, and of stderr, to keep |
| `-i`, `--stdin` | | Send hako's standard input to the command |
| `-t`, `--tty` | | Attach this terminal (interactive shell) |
| `--raw` | | Print guest output to a terminal unfiltered |

## hako down

```
hako down NAME [--commit NAME]
```

Destroys a sandbox started with `hako up`.

| Option | Effect |
|---|---|
| `--commit NAME` | Save the sandbox's disk as a named commit first |

## hako ps

```
hako ps [--json]
```

Lists sandboxes started with `hako up` in a table, with status, image, network
mode, CPUs, memory, disk, start time (`RUN DATE`) and time since then
(`RUN TIME`, in seconds, minutes, hours or days). `--json` also lists the mounts.

## hako ls

```
hako ls
```

Lists running sandboxes and saved commits in one table, with status, image,
disk, and creation and modification times. `hako ps` shows a sandbox's network,
CPUs and memory.

## hako pull

```
hako pull [REF] [--update]
```

Fetches an image into the local store. The default is
`docker.io/library/alpine:3.20`.

| Option | Effect |
|---|---|
| `--update` | Ask the registry again even if the image is cached, to pick up a moved tag |

## hako commit

```
hako commit ls
hako commit save SANDBOX NAME [--force]
hako commit rm NAME
hako commit resize NAME --size MIB
```

| Subcommand | Effect |
|---|---|
| `ls` | List commits |
| `save` | Save the disk of a running `hako up` sandbox as a commit, without stopping it. `--force` replaces an existing commit of that name |
| `rm` | Remove a commit |
| `resize` | Grow a commit's disk to `--size` MiB. Needs e2fsprogs. Shrinking is refused |

Do not run `resize` while a sandbox that will commit to the same name is open:
its commit replaces the result.

## hako network

```
hako network create NAME [--mode nat|internal] [--subnet CIDR]
hako network ls [--json]
hako network rm NAME
```

| Subcommand | Effect |
|---|---|
| `create` | Create a named network. VMs join it with `--net nat:NAME` or `--net internal:NAME` |
| `ls` | List networks with mode, subnet and member count |
| `rm` | Remove a network. Refused while a VM is on it |

| Option | Default | Effect |
|---|---|---|
| `--mode MODE` | `nat` | `nat`: the internet, the Mac, and the other VMs on the network. `internal`: only the other VMs on it |
| `--subnet CIDR` | first free /24 from `192.168.100.0` | IPv4 subnet, prefix /16 to /29. Refused if it overlaps another network. The default skips subnets of the Mac's own interfaces |

`nat:default` is created on first use. A network lasts until `hako network rm`
or until its holder process dies; `hako gc` removes the files of a dead one.
VMs on different networks cannot reach each other.

Egress profiles are files, not networks: `~/.hako/egress/PROFILE.json` holds
`{"hosts": ["example.com", "*.example.org"]}`, and `--net egress:PROFILE` uses
it. Add `"tlsOnly": true` to refuse connections that are not TLS: without TLS
the gateway cannot tell which site on a shared address the guest asks for. Each egress VM has a gateway of its own in its hako process. Refused names
and connections are logged to `~/.hako/egress.log`.

## hako mcp

```
hako mcp [options]
```

Serves hako as an MCP tool server on stdio. By default every guest is offline,
no host directory is shared, and only cached images can be used.

| Option | Default | Effect |
|---|---|---|
| `--image REF` | `docker.io/library/alpine:3.20` | Default image |
| `--mount HOST:GUEST[:ro]` | | Share a host directory with every sandbox. Repeatable |
| `--allow-net LIST` | | Network modes tools may ask for, comma-separated: `nat` (= `nat:default`), `nat:NAME`, `internal` (any internal network), `internal:NAME`, `egress` (any profile), `egress:PROFILE`. A call asking for plain `nat` gets the first NAT network listed. `host-only` and `bridged` are never granted |
| `--allow-network` | | Same as `--allow-net nat` |
| `--allow-pull` | | Allow images that are not cached. The host then contacts the registry in the image name |
| `--allow-mount-under DIR` | | Allow tools to share directories under DIR. Repeatable |
| `--allow-mounts` | | Allow any host directory except your home directory and its parents |
| `--allow-commit-overwrite` | | Allow tools to replace an existing commit |
| `--max-memory MIB` | `4096` | Largest guest memory a tool may ask for |
| `--max-cpus N` | `4` | Largest vCPU count a tool may ask for |
| `--max-timeout S` | `600` | Longest command timeout a tool may ask for |
| `--max-output BYTES` | `262144` | Bytes of stdout, and of stderr, returned per command |
| `--max-sandboxes N` | `8` | Persistent sandboxes that may exist at once |
| `--max-concurrent N` | `4` | One-shot runs that may execute at once; more wait |
| `--idle-timeout S` | `900` | Stop a persistent sandbox after S idle seconds |
| `--no-protect` | | Do not restore git config, git hooks and tool settings in writable shares |

The tools are described in [agents.md](agents.md).

## hako bench

```
hako bench [VM options] [--execs N] [--json]
```

Boots one VM and times boot, N execs and stop.

| Option | Default | Effect |
|---|---|---|
| `--execs N` | `20` | Number of execs to time |
| `--json` | | Print the numbers as one JSON object |

## hako gc

```
hako gc [--snapshots] [--quarantine]
```

Removes leftovers from crashed runs: sandbox files, finished share clean-ups,
and networks whose holder died.

| Option | Effect |
|---|---|
| `--snapshots` | Also drop the flattened image cache. Each image's cache is rebuilt on its next run |
| `--quarantine` | Also drop the copies of files the share guard replaced |

## hako info

```
hako info [--json]
```

Shows versions, paths, cached images, commits and live runs.
