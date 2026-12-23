<p align="center">
  <h1 align="center">HakoVM</h1>
</p>

<p align="center">
  <strong>Firecracker-class microVMs for macOS. Built for AI agents.</strong>
</p>

<p align="center">
  <a href="https://github.com/las7/HakoVM/actions"><img src="https://github.com/las7/HakoVM/actions/workflows/build.yml/badge.svg" alt="Build"></a>
  <a href="https://github.com/las7/HakoVM/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="License"></a>
  <img src="https://img.shields.io/badge/platform-macOS%2026%2B%20%7C%20Apple%20Silicon-lightgrey" alt="Platform">
  <img src="https://img.shields.io/badge/swift-6.0-orange" alt="Swift">
</p>

<p align="center">
  <a href="#install"><strong>Install</strong></a> · <a href="docs/agents.md"><strong>Agents</strong></a> · <a href="docs/rl-environments.md"><strong>RL environments</strong></a> · <a href="docs/security-applications.md"><strong>Security work</strong></a> · <a href="docs/security.md"><strong>Security model</strong></a> · <a href="docs/performance.md"><strong>Performance</strong></a> · <a href="CHANGELOG.md"><strong>Changelog</strong></a>
</p>

Boot a hardware-isolated Linux VM from any OCI image in about 300 ms, run
commands in it at ~10 ms each, throw it away. No daemon, no Docker, no root.
From the CLI the guest is online through NAT by default; `--net none` takes the
network card away. The MCP server and the Claude Code hook start offline.

```bash
curl -fsSL https://raw.githubusercontent.com/las7/HakoVM/main/install.sh | sh
hako run --mount "$PWD:/work" --cwd /work -- python3 -c 'print("hello from a VM")'
```

Two ways to use a VM:

```bash
# One command, one VM, gone afterwards (~0.3 s)
hako run --image python:3.12-alpine -- python3 -c 'print(6 * 7)'

# A VM that stays up: files and processes persist, each command takes ~10-40 ms
hako up dev --image python:3.12-alpine --mount "$PWD:/work"
hako exec dev -- pip list
hako exec dev --cwd /work -- python3 main.py
hako down dev
```

| Fresh VM → first command | Command in a running VM | Isolation |
|---|---|---|
| **~300 ms** | **~10 ms** through MCP or the Python client, ~40 ms through `hako exec` | one VM, one Linux kernel, per sandbox |

Numbers and method: [docs/performance.md](docs/performance.md). Against Docker,
Apple `container` and Lima: [docs/comparison.md](docs/comparison.md).

## Why

Firecracker needs KVM, so it does not run on a Mac. Docker Desktop, OrbStack
and Lima give you one big shared VM. Apple's `container` CLI is close, but it
is a general container tool with a daemon and a network stack you may not want.

HakoVM is a thin Swift runtime on Apple's open-source
[Containerization](https://github.com/apple/containerization) framework, shaped
for one job: giving a program you do not trust a disposable machine it cannot
get out of.

```mermaid
flowchart LR
    A["agent · trainer · analyst<br/>(CLI · MCP · Python · Claude Code hook)"] --> H["hako<br/>no daemon, no root"]
    H -->|"Virtualization.framework"| VM["microVM<br/>own Linux kernel · no NIC"]
    H -->|"clonefile"| D["~/.hako<br/>images · commits"]
    W["your project dir"] <-->|"virtiofs, only what you --mount,<br/>read-only if you say :ro"| VM
    VM -->|"stdout · exit code (untrusted)"| A
```

## What it is for

### Coding agents

Give the agent a shell that is not your Mac. Three integrations, all in
[docs/agents.md](docs/agents.md):

```bash
# MCP: any MCP client gets hako_run plus persistent sandbox tools
claude mcp add hako -- hako mcp --image python:3.12-alpine --mount "$PWD:/work"
```

```json
// Claude Code hook: every Bash call the agent makes runs in a VM with only the project shared
{"hooks": {"PreToolUse": [{"matcher": "Bash",
  "hooks": [{"type": "command", "command": "python3 /path/to/HakoVM/hooks/claude-code-bash.py"}]}]}}
```

```python
# Python: wire sandbox.exec into any tool-calling loop (see examples/agent_tools.py)
from hakovm import Hako
with Hako() as hk, hk.sandbox(image="python:3.12-alpine") as sb:
    sb.write_file("/work/a.py", "print(6 * 7)")
    print(sb.exec("python3 /work/a.py").stdout)
```

A writable project share is the one place a guest can touch your files, so
hako guards it: after a run it removes links that point out of the share and
puts back the files host tools obey without being asked (git config and hooks,
editor and agent settings). Details and limits in [docs/security.md](docs/security.md).

### RL environments and evals

Every episode is a fresh VM cloned from a prepared image in ~0.3 s, and
episodes run side by side. `hakovm.gym.HakoEnv` follows the Gymnasium API; the
example grades in a second, clean VM so a policy cannot edit the tests or fake
the output. See [docs/rl-environments.md](docs/rl-environments.md).

```bash
hako run --image python:3.12-alpine --commit py-deps -- pip install pytest
python3 examples/rl_env.py
# honest                           reward 1   (boot 303 ms, episode 1583 ms)
# cheats by editing the tests      reward 0
# cheats by faking the output      reward 0
```

### Security work

Open files you do not trust somewhere that is not your Mac: a read-only share,
no network (`--net none`), parsers running in a VM that is destroyed afterwards. Try an
install script and see what it changes. Run a tool from the internet with only
one directory visible. See [docs/security-applications.md](docs/security-applications.md)
for what this is good for and where it stops (it is not a malware lab).

```bash
hako run --net none --mount ~/Downloads/suspicious:/samples:ro -- sh -c 'cd /samples && sha256sum * && file *'
```

## Networking

`--net` picks what the guest's one network card is connected to. The full
guide, with how each mode decides what gets through, is
[docs/networking.md](docs/networking.md).

| Mode | The guest reaches |
|---|---|
| `nat` (CLI default, = `nat:default`) | the internet, services on the Mac that listen on all interfaces, and other VMs on the same NAT network |
| `nat:NAME` | the same, on a network made with `hako network create NAME`; VMs on different NAT networks cannot reach each other |
| `host-only` | the Mac only, on a network of its own: not the internet, not other VMs |
| `internal:NAME` | other VMs on the same internal network, nothing else: no gateway, no Mac, no internet |
| `egress:PROFILE` | only the host names listed in `~/.hako/egress/PROFILE.json`, over TCP; DNS comes from hako |
| `bridged:IFACE` | the Mac's LAN as a host of its own on `en0`/`en1`, with an address from the LAN's DHCP server (or `--ip CIDR --gateway ADDR`). Expert option: see below |
| `none` | nothing; the guest has no network card |

`nat` and `host-only` reach any Mac service listening on all interfaces
(`0.0.0.0`) through the gateway address. Services bound to `127.0.0.1` stay out
of reach. Each NAT or internal network is held by one background `hako`
process; `hako network ls` lists them with their members.

```bash
hako network create lab --mode internal       # VMs on it reach each other only
hako up db --net internal:lab
hako up app --net internal:lab

mkdir -p ~/.hako/egress
echo '{"hosts": ["pypi.org", "*.pythonhosted.org"]}' > ~/.hako/egress/pypi.json
hako run --net egress:pypi --image python:3.12-alpine -- pip install requests
```

An egress guest gets DNS answers only for the listed names, and connects only
to addresses those answers returned. For TLS, the server name has to match.
Loopback, the Mac's own addresses and vmnet subnets are refused even when a
listed name resolves to them. Plain HTTP to a listed name's address can ask for
any site sharing that address; `"tlsOnly": true` in the profile refuses it. Refusals are logged to `~/.hako/egress.log`.
**`bridged` puts a hostile guest on your LAN.** It can reach every device there
(printers, NAS, routers' admin pages, other computers) and the Mac's own
services, and devices on the LAN can reach it. hako only lets IPv4 and ARP
out, from the MAC and address it gave the guest, so the guest cannot pose as
another device or answer DHCP. There is no IPv6. Use it for work that needs a LAN presence, never for untrusted code.
MCP clients never get it.

## Dependencies without a network

Install once with the network and commit the result; every later run boots a
copy-on-write clone of it, and can run offline:

```bash
hako run --image python:3.12-alpine --commit py-deps -- pip install numpy pandas requests
hako run --net none --from py-deps --mount .:/work --cwd /work -- python3 analysis.py
hako commit save dev checkpoint-1          # snapshot a running sandbox without stopping it
```

Commits layer (`--from py-deps --commit py-deps-ml`), and ten sandboxes booting
from one commit each get their own clone. More in [docs/dependencies.md](docs/dependencies.md).

## CLI

```bash
hako setup                                  # one-time: kernel + guest init + alpine
hako pull [--update] [image]                # cache an image; --update re-checks the registry
hako info                                   # versions, paths, cached images, commits, live runs

hako run [opts] -- <cmd...>                 # fresh VM, one command, destroy
hako up [NAME] [opts]                       # boot a VM that stays up
hako exec NAME [--cwd D] [--env K=V] [--timeout S] [-i | -t] -- <cmd...>
hako ps | hako down NAME [--commit C]       # list, destroy (optionally saving the disk)
hako ls                                     # running sandboxes and commits in one table

# VM options (run, up)
  --image python:3.12-alpine                # any OCI image; short names resolve like Docker
  --from NAME                               # boot a clone of a commit
  --mount /host/dir:/guest[:ro]             # share a directory (repeatable); :ro is enforced by the host
  --net MODE                                # none | nat (default) | nat:NAME | host-only | internal:NAME | egress:PROFILE | bridged:IFACE
  --ip CIDR --gateway ADDR                  # with bridged: a static address instead of DHCP
  --cpus 2 --memory 1024 --fs-size 2048     # size the VM; with --from, a larger --fs-size grows the disk
  --lean                                    # minimal guest mounts
  --privileged                              # all capabilities in the guest (e.g. dockerd)
  --systemd                                 # boot /sbin/init so systemctl works; implies --privileged
  --protect PATH | --no-protect             # add to, or turn off, the share guard

# run options
  --commit NAME                             # save the disk if the command exits 0
  --timeout 60                              # kill at 60 s, exit 124
  --json                                    # one JSON object: stdout, stderr, exit, timings
  -i                                        # forward stdin to the command
  -t                                        # attach this terminal; any exit but a timeout commits
  --max-output BYTES                        # cap on captured stdout and stderr (default 8 MiB)

hako commit ls | save SANDBOX NAME | rm NAME | resize NAME --size MIB
hako network create NAME [--subnet CIDR] | ls | rm NAME   # named NAT networks
hako mcp [--allow-net nat] [--allow-pull] [--allow-mount-under DIR] ...   # MCP server on stdio
hako bench [--json]                         # boot / exec / stop timings
hako gc [--snapshots] [--quarantine]        # remove leftovers and rebuildable caches
```

Exit codes: the command's own code; `124` when it was killed at the timeout;
`125` when hako could not run it at all.

Every command and option, with defaults: [docs/cli.md](docs/cli.md).

## Install

Apple Silicon and macOS 26 or later. No sudo, no developer account.

```bash
curl -fsSL https://raw.githubusercontent.com/las7/HakoVM/main/install.sh | sh
```

That downloads the latest release, checks its SHA-256, puts `hako` in
`~/.local/bin` and runs `hako setup`, which fetches a 28 MB Linux kernel built
from Apple's Containerization config and caches Apple's guest init plus alpine.
Everything lives under `~/.hako` (or `$HAKO_HOME`).

From source, with Xcode 26:

```bash
git clone https://github.com/las7/HakoVM && cd HakoVM
make install          # build, sign with the virtualization entitlement, copy to ~/.local/bin
hako setup
```

The Python client has no dependencies:

```bash
pip install "git+https://github.com/las7/HakoVM#subdirectory=python"
```

Upgrading from 0.3: install the new binary and run anything; the first run
fetches the new guest init (about 20 s, once). Existing commits keep working.
Read the [changelog](CHANGELOG.md) for the defaults that changed.

## Documentation

| Topic | Link |
|---|---|
| CLI reference: every command and option | [docs/cli.md](docs/cli.md) |
| Networking: every `--net` mode, egress profiles, bridged, MCP | [docs/networking.md](docs/networking.md) |
| Network modes: security audit and SRS check | [docs/network-security-audit.md](docs/network-security-audit.md) |
| Command examples | [docs/examples.md](docs/examples.md) |
| Using it from agents (MCP, Claude Code hook, Python, CLI JSON) | [docs/agents.md](docs/agents.md) |
| RL environments and evals | [docs/rl-environments.md](docs/rl-environments.md) |
| Security work: untrusted files, scripts and tools | [docs/security-applications.md](docs/security-applications.md) |
| Security model, what was tested, known limits | [docs/security.md](docs/security.md) |
| Performance and where the time goes | [docs/performance.md](docs/performance.md) |
| Dependencies: commit, mounts, images | [docs/dependencies.md](docs/dependencies.md) |
| Interactive shells, systemd and Docker | [docs/systemd-docker.md](docs/systemd-docker.md) |
| Architecture | [docs/architecture.md](docs/architecture.md) |
| Design for AI workloads | [docs/design.md](docs/design.md) |
| vs Docker, Apple container, Lima | [docs/comparison.md](docs/comparison.md) |
| Roadmap | [docs/roadmap.md](docs/roadmap.md) |
| Contributing | [CONTRIBUTING.md](CONTRIBUTING.md) |

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
